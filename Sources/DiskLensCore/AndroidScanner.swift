import Foundation

/// Scans a phone's storage by having the phone list all its files in one go.
public final class AndroidScanner: @unchecked Sendable {
    public let storage: PhoneStorage
    public let progress: ScanProgress
    private let adb: ADB
    private let threshold: Int64

    public init(adb: ADB, storage: PhoneStorage, threshold: Int64, progress: ScanProgress = ScanProgress()) {
        self.adb = adb; self.storage = storage; self.threshold = threshold; self.progress = progress
    }

    /// Starts each record. Unlike a line break, it doesn't appear in file names.
    static let mark: UInt8 = 1
    static let end = "END"

    /// `xargs` and not `find -exec … +`, which fails on large folders on some phones and leaves files out.
    static func listScript(path: String) -> String {
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "cd \(quoted) && find . -print0 | xargs -0 stat -c \"$(printf '\\001')%f|%s|%b|%Y|%n\"; printf '\\001\(end)\\n'"
    }

    /// Nil when stopped. Blocks, so don't call it from a Swift concurrency thread.
    public func scanSync() throws -> ScanResult? {
        let start = Date()
        let tree = PhoneTree(rootPath: storage.path, threshold: threshold, now: start)
        var buffer = Data()
        var isFinished = false
        func take(_ record: Data) {
            guard !record.isEmpty else { return }
            let text = String(decoding: record, as: UTF8.self)
            if text == Self.end + "\n" { isFinished = true } else { tree.add(record: text) }
        }
        let (_, errors) = try adb.stream(["-s", storage.serial, "shell", "-n", "-T", Self.listScript(path: storage.path)],
                                         shouldStop: { [progress] in progress.isCancelled }) { chunk in
            buffer.append(chunk)
            let files = tree.files, folders = tree.folders, bytes = tree.bytes
            guard let last = buffer.lastIndex(of: Self.mark) else { return }
            for r in buffer[..<last].split(separator: Self.mark) { take(Data(r)) }
            buffer = Data(buffer[last...])
            progress.record(files: tree.files - files, folders: tree.folders - folders, bytes: tree.bytes - bytes, path: tree.lastPath)
        }
        if progress.isCancelled { return nil }
        for r in buffer.split(separator: Self.mark) { take(Data(r)) }
        guard isFinished else { throw PhoneError.interrupted }
        if errors.contains("too long") { throw PhoneError.failed("The phone couldn't list all of its files.") }
        guard tree.hasRoot else { throw PhoneError.failed("The phone didn't allow its storage to be read. Unlock it and try again.") }
        let (root, stats) = tree.finish(unreadable: Self.unreadable(in: errors, root: storage.path))
        return ScanResult(rootPath: storage.root, root: root, stats: stats, date: start,
                          duration: Date().timeIntervalSince(start), threshold: threshold, wasCancelled: false)
    }

    /// Folders from lines such as "find: ./Android/data/x: Permission denied".
    static func unreadable(in errors: String, root: String) -> [String] {
        errors.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("find: ./"), let tail = line.range(of: ": Permission denied", options: .backwards) else { return nil }
            return root + line[line.index(line.startIndex, offsetBy: 7)..<tail.lowerBound]
        }
    }
}

/// Builds the same kind of tree as `DiskScanner` from a flat list in which folders come before their contents.
final class PhoneTree {
    private final class Dir {
        let node: FileNode
        let override: FileCategory?
        let ownSize: Int64
        var folded = Folder()
        var subfolders: [Dir] = []
        var isEmpty = true
        init(node: FileNode, override: FileCategory?, ownSize: Int64) { self.node = node; self.override = override; self.ownSize = ownSize }
    }

    private let rootPath: String
    private let threshold: Int64
    private let now: Date
    private let stats = ScanStats()
    private var dirs: [String: Dir] = [:]
    private(set) var files = 0
    private(set) var folders = 0
    private(set) var bytes: Int64 = 0
    private(set) var lastPath = ""
    var hasRoot: Bool { dirs["."] != nil }

    init(rootPath: String, threshold: Int64, now: Date) {
        self.rootPath = rootPath; self.threshold = threshold; self.now = now
    }

    private func keep(_ size: Int64, _ logical: Int64) -> Bool { threshold <= 0 || size >= threshold || logical >= threshold }

    /// Adds "mode|size|blocks|modified|./path\n". Anything else is ignored.
    func add(record: String) {
        let f = record.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false)
        guard f.count == 5, let mode = UInt32(f[0], radix: 16), let logical = Int64(f[1]), let blocks = Int64(f[2]),
              let seconds = TimeInterval(f[3]) else { return }
        let path = f[4].hasSuffix("\n") ? String(f[4].dropLast()) : String(f[4])
        let size = blocks * 512
        let isDirectory = mode & 0xF000 == 0x4000
        let modified = Date(timeIntervalSince1970: seconds)

        if path == "." {
            guard isDirectory, !hasRoot else { return }
            let node = FileNode(name: rootPath, isDirectory: true)
            node.modified = modified
            dirs["."] = Dir(node: node, override: nil, ownSize: size)
            folders += 1; bytes += size
            return
        }
        guard let slash = path.lastIndex(of: "/"), let parent = dirs[String(path[..<slash])] else { return }
        let name = String(path[path.index(after: slash)...])
        guard !name.isEmpty else { return }
        parent.isEmpty = false
        let hidden = parent.node.isHidden || name.hasPrefix(".")
        bytes += size
        if isDirectory {
            guard dirs[path] == nil else { return }
            let override = Self.folderCategory(path: path, name: name) ?? parent.override
            let node = FileNode(name: name, isDirectory: true, isHidden: hidden, category: override ?? .other)
            node.modified = modified
            let dir = Dir(node: node, override: override, ownSize: size)
            dirs[path] = dir
            parent.subfolders.append(dir)
            folders += 1
            lastPath = rootPath + path.dropFirst()
            return
        }
        files += 1
        let ext = Categorizer.ext(of: name)
        let category = Self.fileCategory(name: name, ext: ext, override: parent.override)
        let age = Categorizer.ageBucket(modified, now: now)
        stats.addFile(category, ext: ext, age: age, size: size, logical: logical)
        let p = parent.node
        p.size += size; p.logicalSize += logical; p.fileCount += 1
        if keep(size, logical) {
            let node = FileNode(name: name, isDirectory: false, isHidden: hidden, category: category)
            node.size = size; node.logicalSize = logical
            // Creation dates aren't available, and phones don't record when a file was opened.
            node.modified = modified
            p.attach(node)
        } else {
            p.smallSize += size; p.smallLogicalSize += logical; p.smallCount += 1
            parent.folded.add(FoldedEntry(category: category, age: UInt8(age), ext: ext, size: size, logical: logical, count: 1))
        }
    }

    func finish(unreadable: [String]) -> (FileNode, ScanStats) {
        let blocked = Set(unreadable)
        guard let root = dirs["."] else { return (FileNode(name: rootPath, isDirectory: true), stats) }
        total(root, path: rootPath, blocked: blocked)
        stats.fileCount = files
        stats.dirCount = folders
        stats.inaccessible = Array(unreadable.prefix(1000))
        stats.inaccessibleCount = unreadable.count
        dirs = [:]
        return (root.node, stats)
    }

    private func total(_ d: Dir, path: String, blocked: Set<String>) {
        let n = d.node
        n.size += d.ownSize
        stats.addBytes(n.category, size: d.ownSize, logical: 0)
        if d.isEmpty, !blocked.contains(path), stats.emptyDirs.count < ScanStats.maxListed { stats.emptyDirs.append(path) }
        for sub in d.subfolders {
            let c = sub.node
            total(sub, path: path + "/" + c.name, blocked: blocked)
            n.size += c.size; n.logicalSize += c.logicalSize
            n.fileCount += c.fileCount; n.dirCount += c.dirCount + 1
            if keep(c.size, c.logicalSize) {
                n.attach(c)
            } else {
                n.smallSize += c.size; n.smallLogicalSize += c.logicalSize; n.smallCount += 1
                d.folded.add(c, now: now)
            }
        }
        n.folded = d.folded.entries
        n.sortChildrenBySize()
    }

    // MARK: Rules

    static func folderCategory(path: String, name: String) -> FileCategory? {
        if name.hasPrefix(".Trash") || name.hasPrefix(".trash") { return .trash }
        let lower = name.lowercased()
        if lower == "cache" || lower == ".cache" || lower == ".thumbnails" { return .caches }
        if path == "./Android/data" || path == "./Android/obb" || path == "./Android/media" { return .appData }
        return nil
    }

    static func fileCategory(name: String, ext: String, override: FileCategory?) -> FileCategory {
        // Android hides deleted photos and videos under this name until they expire.
        if name.hasPrefix(".trashed-") { return .trash }
        if ["apk", "apks", "apkm", "xapk"].contains(ext), override == nil || override == .appData { return .archives }
        return Categorizer.fileCategory(ext: ext, override: override)
    }
}
