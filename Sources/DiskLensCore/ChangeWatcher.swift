import Foundation
import CoreServices

/// A position in the log of file changes that macOS keeps for each disk.
public struct ChangeCheckpoint: Codable, Sendable, Equatable {
    public var eventID: UInt64
    /// Identifies the disk's log. It changes when the log is lost or replaced.
    public var log: String
    /// Tells the disk from another one with the same name.
    public var volume: String?
    /// Used space that the scan didn't account for, when the two were last compared.
    public var unexplained: Int64?

    /// Nil when the disk doesn't keep a log.
    public static func current(for path: String) -> ChangeCheckpoint? {
        guard let log = logID(for: path) else { return nil }
        return ChangeCheckpoint(eventID: FSEventsGetCurrentEventId(), log: log, volume: volumeID(for: path))
    }

    static func logID(for path: String) -> String? {
        var st = stat()
        guard lstat(path, &st) == 0, let id = FSEventsCopyUUIDForDevice(st.st_dev) else { return nil }
        return CFUUIDCreateString(nil, id) as String
    }

    static func volumeID(for path: String) -> String? {
        try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    public enum Coverage: Sendable {
        /// Every change since the checkpoint can be listed.
        case complete
        /// The log started over when the disk was connected. Changes before that show only in the used space.
        case sinceConnected
        case none
    }

    public func coverage(for path: String) -> Coverage {
        guard let now = Self.current(for: path), eventID <= now.eventID, volume == now.volume else { return .none }
        if log == now.log { return .complete }
        // Disks in formats such as exFAT get a new log each time. On Mac formats a new log means the old one was lost.
        return volume != nil && unexplained != nil && !Self.isMacFormat(path) ? .sinceConnected : .none
    }

    static func isMacFormat(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        let type = withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return type == "apfs" || type == "hfs"
    }
}

extension ScanResult {
    /// Folders where macOS keeps its own records. They change without being logged.
    private static let systemRecords = [".fseventsd", ".Spotlight-V100"]

    /// Used space on the disk minus what the tree accounts for. It only moves if the tree has missed changes.
    /// Nil unless a whole disk was scanned.
    public func unexplainedSpace() -> Int64? {
        guard let v = VolumeInfo.containing(rootPath), v.path == rootPath else { return nil }
        var recordsNow: Int64 = 0, recordsInTree: Int64 = 0
        for name in Self.systemRecords {
            let path = (rootPath == "/" ? "" : rootPath) + "/" + name
            recordsInTree += root.children.first { $0.name == name }?.size ?? 0
            let files = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
            for case let u as URL in files ?? .init() {
                recordsNow += Int64((try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
            }
        }
        return (v.used - recordsNow) - (root.size - recordsInTree)
    }

    /// Moves the checkpoint to the disk's current log once the results are known to match the disk.
    public func adoptCurrentLog() {
        if let log = ChangeCheckpoint.logID(for: rootPath) { checkpoint?.log = log }
    }
}

/// Reports folders whose contents changed: first those since a checkpoint, then new ones as they happen.
public final class ChangeWatcher: @unchecked Sendable {
    public struct Batch: Sendable {
        /// Folders whose direct contents changed.
        public var folders = Set<String>()
        /// Folders where changes were dropped, so everything below may differ.
        public var trees = Set<String>()
        public var lastEventID: UInt64 = 0
        /// Everything before the watcher started has now been reported.
        public var isCaughtUp = false
        /// The log can't say what changed. Only a new scan can.
        public var isLost = false
        public init() {}

        public mutating func merge(_ o: Batch) {
            folders.formUnion(o.folders); trees.formUnion(o.trees)
            lastEventID = max(lastEventID, o.lastEventID)
            isCaughtUp = isCaughtUp || o.isCaughtUp
            isLost = isLost || o.isLost
        }
    }

    private final class Relay { weak var watcher: ChangeWatcher? }

    private let root: String
    private let realRoot: String
    private let skip: [String]
    private let handler: @Sendable (Batch) -> Void
    private let queue = DispatchQueue(label: "DiskLens.changes", qos: .utility)
    private var stream: FSEventStreamRef?

    public init?(root: String, since eventID: UInt64, handler: @escaping @Sendable (Batch) -> Void) {
        self.root = root
        // Changes are reported with symbolic links resolved.
        guard let real = realpath(root, nil) else { return nil }
        realRoot = String(cString: real)
        free(real)
        skip = root == "/" ? DiskScanner.skippedAtRoot : []
        self.handler = handler

        let relay = Relay()
        relay.watcher = self
        var context = FSEventStreamContext()
        // The stream keeps the relay alive, so a callback that is still running stays valid.
        context.info = Unmanaged.passUnretained(relay).toOpaque()
        context.retain = { info in _ = Unmanaged<Relay>.fromOpaque(info!).retain(); return info }
        context.release = { info in Unmanaged<Relay>.fromOpaque(info!).release() }
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let me = Unmanaged<Relay>.fromOpaque(info!).takeUnretainedValue().watcher else { return }
            let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            me.receive(list, flags: UnsafeBufferPointer(start: flags, count: count), ids: UnsafeBufferPointer(start: ids, count: count))
        }
        let options = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot
            | kFSEventStreamCreateFlagFullHistory
        guard let s = FSEventStreamCreate(nil, callback, &context, [realRoot] as CFArray, eventID, 1, UInt32(options)) else { return nil }
        stream = s
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else { stop(); return nil }
    }

    deinit { stop() }

    public func stop() {
        guard let s = stream else { return }
        stream = nil
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
    }

    private func receive(_ paths: [String], flags: UnsafeBufferPointer<FSEventStreamEventFlags>, ids: UnsafeBufferPointer<FSEventStreamEventId>) {
        var batch = Batch()
        for (i, path) in paths.enumerated() {
            let flag = Int(flags[i])
            if flag & kFSEventStreamEventFlagHistoryDone != 0 { batch.isCaughtUp = true; continue }
            if flag & (kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged) != 0 { batch.isLost = true; continue }
            batch.lastEventID = max(batch.lastEventID, ids[i])
            if flag & (kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) != 0 { continue }
            guard let p = localPath(path) else { continue }
            if flag & kFSEventStreamEventFlagMustScanSubDirs != 0 {
                if p == root { batch.isLost = true } else { batch.trees.insert(p) }
            } else {
                batch.folders.insert(p)
            }
        }
        handler(batch)
    }

    /// Translates a reported path to one below `root`, or nil if the scan doesn't cover it.
    func localPath(_ path: String) -> String? {
        var p = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        if root == "/" {
            let data = "/System/Volumes/Data"
            if p == data { return "/" }
            if p.hasPrefix(data + "/") { p = String(p.dropFirst(data.count)) }
            return skip.contains { p == $0 || p.hasPrefix($0 + "/") } ? nil : p
        }
        if p == realRoot { return root }
        guard p.hasPrefix(realRoot + "/") else { return nil }
        return root + p.dropFirst(realRoot.count)
    }
}
