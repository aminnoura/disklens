import Foundation
import Darwin

/// Thread-safe progress shared between the scanner and the UI.
public final class ScanProgress: @unchecked Sendable {
    public struct Snapshot: Sendable, Equatable {
        public var files = 0
        public var dirs = 0
        public var bytes: Int64 = 0
        public var currentPath = ""
        public init() {}
    }

    private let lock = NSLock()
    private var snap = Snapshot()
    private var cancelled = false
    /// Test hook, called after each folder is read.
    var onRecord: ((String) -> Void)?
    /// Test hook: seconds each folder read blocks its thread, to imitate a slow disk.
    var readDelay: TimeInterval = 0

    public init() {}

    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    public func snapshot() -> Snapshot { lock.lock(); defer { lock.unlock() }; return snap }

    /// `finished` is false while a large folder is still being listed.
    func record(files: Int, bytes: Int64, path: String, finished: Bool = true) {
        lock.lock()
        snap.files += files; snap.dirs += finished ? 1 : 0; snap.bytes += bytes; snap.currentPath = path
        lock.unlock()
        if finished { onRecord?(path) }
    }

    /// For lists that cover several folders at once.
    public func record(files: Int, folders: Int, bytes: Int64, path: String) {
        lock.lock()
        snap.files += files; snap.dirs += folders; snap.bytes += bytes; snap.currentPath = path
        lock.unlock()
    }
}

/// Category rules inherited from enclosing folders.
public struct DirContext: Sendable {
    public var override: FileCategory?
    /// Set when inside a package; everything below belongs to it.
    public var packageCategory: FileCategory?
    public var hidden = false
    public init() {}
}

struct InodeKey: Hashable { let dev: Int32; let ino: UInt64 }

/// Hard-linked inode -> path of the link that was counted.
typealias LinkTable = [InodeKey: String]

/// Tells a folder from another one that took its name.
struct FolderID: Equatable, Sendable { let ino: UInt64; let created: Date }

/// Limits a scan to part of a tree.
private final class ScanLimits: @unchecked Sendable {
    /// Subfolders this deep are left for later instead of being read.
    var stopDepth = Int.max
    /// Folders already in the tree, which are not read again.
    var known: [String: FolderID] = [:]
    var reused = Set<String>()
    var unreadable = false
    private let lock = NSLock()
    private(set) var pending: [ScanUnit] = []
    func add(_ u: ScanUnit) { lock.lock(); pending.append(u); lock.unlock() }
}

/// A folder that is listed as unread and will be scanned later.
struct ScanUnit: @unchecked Sendable {
    let path: String, name: String, st: stat, info: DiskScanner.ChildInfo, level: Int
    let placeholder: FileNode
}

/// A finished part of a scan, to be put in place of its unread folder.
public struct ScanPart: @unchecked Sendable {
    let placeholder: FileNode, node: FileNode, stats: ScanStats
}

/// The direct contents of one folder, read again.
public struct FolderUpdate: @unchecked Sendable {
    public let path: String
    /// Holds files and new subfolders only; `reused` subfolders stay as they are in the tree.
    let node: FileNode
    let stats: ScanStats
    let reused: Set<String>
    /// How long reading took.
    public let seconds: TimeInterval
}

private struct UncheckedBox<T>: @unchecked Sendable {
    let ptr: UnsafeMutablePointer<T?>
    init(_ p: UnsafeMutablePointer<T?>) { ptr = p }
}

/// Walks a directory tree with POSIX calls, measuring allocated and logical bytes.
public final class DiskScanner: @unchecked Sendable {
    public let rootPath: String
    public let threshold: Int64
    public let progress: ScanProgress
    let skip: Set<String>
    let allowedDevs: Set<Int32>
    let now: TimeInterval
    let parallelDepth: Int
    /// Whether folders keep their inode number while the disk is mounted elsewhere or not at all.
    public let hasStableIDs: Bool

    private let inodeLock = NSLock()
    private let budgetLock = NSLock()
    private var inFlight = 0
    private let maxInFlight = max(8, ProcessInfo.processInfo.activeProcessorCount * 6)

    private func reserve(_ n: Int) -> Bool {
        budgetLock.lock(); defer { budgetLock.unlock() }
        guard inFlight < maxInFlight else { return false }
        inFlight += n
        return true
    }

    private func release(_ n: Int) {
        budgetLock.lock(); inFlight -= n; budgetLock.unlock()
    }
    private var inodeOwners: LinkTable
    /// Set once the tree exists: the owner of a link may have been deleted since.
    private var isRechecking = false

    var links: LinkTable { inodeLock.lock(); defer { inodeLock.unlock() }; return inodeOwners }

    /// - Parameter threshold: files and folders smaller than this are folded into their parent.
    public convenience init(rootPath: String, threshold: Int64, progress: ScanProgress = ScanProgress(), parallelDepth: Int = 3) {
        self.init(rootPath: rootPath, threshold: threshold, progress: progress, parallelDepth: parallelDepth, now: Date(), links: [:])
    }

    /// A scanner for keeping an existing result up to date.
    public convenience init(updating r: ScanResult) {
        self.init(rootPath: r.rootPath, threshold: r.threshold, progress: ScanProgress(), parallelDepth: 3, now: r.date, links: r.links)
        isRechecking = true
    }

    private init(rootPath: String, threshold: Int64, progress: ScanProgress, parallelDepth: Int, now: Date, links: LinkTable) {
        let root = rootPath.count > 1 && rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        self.rootPath = root
        self.threshold = threshold
        self.progress = progress
        self.now = now.timeIntervalSince1970
        inodeOwners = links
        hasStableIDs = ChangeCheckpoint.isMacFormat(root)
        self.parallelDepth = parallelDepth
        var devs = Set<Int32>()
        var st = stat()
        if lstat(root, &st) == 0 { devs.insert(st.st_dev) }
        if root == "/" {
            // The data volume is firmlinked into "/"; count it once, via "/".
            if lstat("/System/Volumes/Data", &st) == 0 { devs.insert(st.st_dev) }
            skip = Set(Self.skippedAtRoot)
        } else {
            skip = []
        }
        allowedDevs = devs
    }

    /// Other disks and special folders that a scan of "/" leaves out.
    static let skippedAtRoot = ["/System/Volumes", "/Volumes", "/dev", "/.nofollow", "/.resolve", "/.vol", "/net", "/home", "/Network"]

    // MARK: Public entry points

    /// Scans the whole root. Work is spread over all cores.
    public func scan() async -> ScanResult {
        let (result, _) = await scanRoot(limits: nil)
        return result
    }

    private func scanRoot(limits: ScanLimits?) async -> (ScanResult, ScanLimits?) {
        let start = Date()
        let checkpoint = ChangeCheckpoint.current(for: rootPath)
        let stats = ScanStats()
        let parentPath = (rootPath as NSString).deletingLastPathComponent
        let info = Self.childInfo(name: (rootPath as NSString).lastPathComponent,
                                  parentName: (parentPath as NSString).lastPathComponent,
                                  parentPath: parentPath, ctx: DirContext())
        var st = stat()
        let root: FileNode
        if lstat(rootPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
            root = await scanDir(rootPath, name: rootPath, st: st, depth: 0, ctx: info.ctx,
                                 isPackage: info.isPackage, outermostPackage: info.isPackage,
                                 category: info.category, stats: stats, limits: limits)
        } else {
            root = FileNode(name: rootPath, isDirectory: true)
            stats.inaccessible.append(rootPath); stats.inaccessibleCount += 1
        }
        root.parent = nil
        let result = ScanResult(rootPath: rootPath, root: root, stats: stats, date: Date(timeIntervalSince1970: now),
                                duration: Date().timeIntervalSince(start), threshold: threshold,
                                wasCancelled: progress.isCancelled)
        result.checkpoint = checkpoint
        result.links = links
        return (result, limits)
    }

    /// Scans in parts, so results can be used while the rest is still being read.
    ///
    /// `begin` gets a tree whose deeper folders are unread. The tree then belongs to the caller,
    /// who puts each part in place with `ScanResult.add(_:)`, and calls `finish(scannedBy:)` at the end.
    public func scanInParts(begin: @escaping @MainActor (ScanResult) -> Void,
                            add: @escaping @MainActor ([ScanPart]) async -> Void) async {
        let first = ScanLimits()
        first.stopDepth = 2
        let (result, _) = await scanRoot(limits: first)
        await begin(result)
        var queue = first.pending
        var ready: [ScanPart] = []
        var lastFlush = Date()
        await withTaskGroup(of: (ScanPart, [ScanUnit]).self) { group in
            var running = 0
            func fill() {
                while running < 8, !progress.isCancelled, let u = queue.popLast() {
                    running += 1
                    group.addTask { await self.scanUnit(u) }
                }
            }
            fill()
            while let (part, more) = await group.next() {
                running -= 1
                ready.append(part)
                queue.append(contentsOf: more)
                fill()
                if Date().timeIntervalSince(lastFlush) > 0.5 {
                    await add(ready)
                    ready = []
                    lastFlush = Date()
                }
            }
        }
        if !ready.isEmpty { await add(ready) }
    }

    private func scanUnit(_ u: ScanUnit) async -> (ScanPart, [ScanUnit]) {
        let limits = ScanLimits()
        // Split large areas such as a home folder further; packages are always read whole.
        if u.level < 4 && !u.info.isPackage { limits.stopDepth = u.level + 2 }
        let stats = ScanStats()
        let node = await scanDir(u.path, name: u.name, st: u.st, depth: u.level, ctx: u.info.ctx,
                                 isPackage: u.info.isPackage, outermostPackage: u.info.isPackage,
                                 category: u.info.category, stats: stats, limits: limits)
        return (ScanPart(placeholder: u.placeholder, node: node, stats: stats), limits.pending)
    }

    /// Blocking variant for tests and command-line use. Don't call it from a Swift concurrency thread.
    public func scanSync() -> ScanResult {
        blocking { await self.scan() }
    }

    public func scanSubtreeSync(_ path: String) -> (FileNode, ScanStats)? {
        blocking { await self.scanSubtree(path) }
    }

    private func blocking<T>(_ work: @escaping @Sendable () async -> T) -> T {
        let sem = DispatchSemaphore(value: 0)
        let box = UnsafeMutablePointer<T?>.allocate(capacity: 1)
        box.initialize(to: nil)
        defer { box.deinitialize(count: 1); box.deallocate() }
        let b = UncheckedBox(box)
        Task.detached(priority: .userInitiated) {
            b.ptr.pointee = await work()
            sem.signal()
        }
        sem.wait()
        return box.pointee!
    }

    /// Rescans one folder inside the root, applying the same category rules as a full scan.
    public func scanSubtree(_ path: String) async -> (FileNode, ScanStats)? {
        guard let (info, outermost) = context(for: path) else { return nil }
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let stats = ScanStats()
        startRechecking()
        let node = await scanDir(path, name: (path as NSString).lastPathComponent, st: st, depth: parallelDepth - 1,
                                 ctx: info.ctx, isPackage: info.isPackage, outermostPackage: outermost,
                                 category: info.category, stats: stats, limits: nil)
        return (node, stats)
    }

    /// Reads one folder again, but not the subfolders in `known`. Nil if it can't be read.
    func refresh(_ path: String, known: [String: FolderID]) async -> FolderUpdate? {
        let start = Date()
        guard let (info, _) = context(for: path) else { return nil }
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let stats = ScanStats()
        let limits = ScanLimits()
        limits.known = known
        startRechecking()
        let node = await scanDir(path, name: path == rootPath ? path : (path as NSString).lastPathComponent, st: st,
                                 depth: path == rootPath ? 0 : parallelDepth - 1,
                                 ctx: info.ctx, isPackage: info.isPackage, outermostPackage: false,
                                 category: info.category, stats: stats, limits: limits)
        if limits.unreadable || node.isIncomplete { return nil }
        return FolderUpdate(path: path, node: node, stats: stats, reused: limits.reused, seconds: Date().timeIntervalSince(start))
    }

    /// The rules that apply to a folder because of where it is.
    private func context(for path: String) -> (ChildInfo, outermostPackage: Bool)? {
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path == rootPath || path.hasPrefix(prefix) else { return nil }
        let rootParent = (rootPath as NSString).deletingLastPathComponent
        var info = Self.childInfo(name: (rootPath as NSString).lastPathComponent,
                                  parentName: (rootParent as NSString).lastPathComponent,
                                  parentPath: rootParent, ctx: DirContext())
        var parentPath = rootPath
        var parentName = (rootPath as NSString).lastPathComponent
        var outermost = info.isPackage
        for comp in path.dropFirst(prefix.count).split(separator: "/").map(String.init) {
            let wasInPackage = info.ctx.packageCategory != nil
            info = Self.childInfo(name: comp, parentName: parentName, parentPath: parentPath, ctx: info.ctx)
            outermost = info.isPackage && !wasInPackage
            parentPath = parentPath == "/" ? "/" + comp : parentPath + "/" + comp
            parentName = comp
        }
        return (info, outermost)
    }

    private func startRechecking() { inodeLock.lock(); isRechecking = true; inodeLock.unlock() }

    /// Decides whether a hard-linked file is counted here (each inode is counted once).
    private func claimInode(_ key: InodeKey, path full: String) -> Bool {
        inodeLock.lock(); defer { inodeLock.unlock() }
        if let owner = inodeOwners[key], owner != full {
            guard isRechecking else { return false }
            var st = stat()
            if lstat(owner, &st) == 0, st.st_ino == key.ino, st.st_dev == key.dev { return false }
        }
        inodeOwners[key] = full
        return true
    }

    // MARK: Rules

    struct ChildInfo { var ctx: DirContext; var isPackage: Bool; var category: FileCategory }

    static func childInfo(name: String, parentName: String, parentPath: String, ctx: DirContext) -> ChildInfo {
        var c = ctx
        c.hidden = ctx.hidden || name.hasPrefix(".")
        if let pc = ctx.packageCategory { return ChildInfo(ctx: c, isPackage: false, category: pc) }
        let ext = Categorizer.ext(of: name)
        if !ext.isEmpty, let pcat = Categorizer.packageExtensions[ext] {
            // Sticky folder categories (Trash, Caches, Developer…) win over the package type.
            let sticky = ctx.override != nil && ctx.override != .appData
            let eff = sticky ? ctx.override! : pcat
            c.packageCategory = eff
            return ChildInfo(ctx: c, isPackage: true, category: eff)
        }
        if let o = Categorizer.directoryOverride(name: name, parentName: parentName, parentPath: parentPath) {
            if ctx.override == nil || ctx.override == .appData || ctx.override == .system { c.override = o }
        }
        return ChildInfo(ctx: c, isPackage: false, category: c.override ?? .other)
    }

    // MARK: Walking

    @inline(__always)
    private static func seconds(_ ts: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1e9)
    }

    private func applyDates(_ node: FileNode, _ st: stat) {
        node.modified = Self.seconds(st.st_mtimespec)
        node.created = Self.seconds(st.st_birthtimespec)
        node.accessed = Self.seconds(st.st_atimespec)
    }

    private func keep(_ size: Int64, _ logical: Int64) -> Bool {
        threshold <= 0 || size >= threshold || logical >= threshold
    }

    private enum Listing: @unchecked Sendable {
        /// `files` and `bytes` were already reported to `progress`.
        case entries([(String, stat?)], files: Int, bytes: Int64)
        case unreadable, cancelled
    }

    /// Disk reads block, so they get their own threads. On Swift's shared thread pool,
    /// a slow disk would block every thread and freeze the rest of the app.
    private let readQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "DiskLens.read"
        q.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount)
        q.qualityOfService = .userInitiated
        return q
    }()

    private func list(_ path: String) async -> Listing {
        await withCheckedContinuation { c in
            readQueue.addOperation { [progress] in
                c.resume(returning: Self.listNow(path, progress: progress))
            }
        }
    }

    private static func listNow(_ path: String, progress: ScanProgress) -> Listing {
        if progress.isCancelled { return .cancelled }
        if progress.readDelay > 0 { Thread.sleep(forTimeInterval: progress.readDelay) }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return .unreadable }
        var entries: [(String, stat?)] = []
        var files = 0, reportedFiles = 0
        var bytes: Int64 = 0, reportedBytes: Int64 = 0
        DirectoryReader.read(fd: fd, body: { name, info in
            entries.append((name, info))
            if let st = info, st.st_mode & S_IFMT != S_IFDIR, st.st_nlink <= 1 {
                files += 1
                bytes += Int64(st.st_blocks) * 512
            }
        }, batch: {
            // Keeps the numbers moving while a very large folder is being listed.
            progress.record(files: files - reportedFiles, bytes: bytes - reportedBytes, path: path, finished: false)
            reportedFiles = files
            reportedBytes = bytes
        })
        return .entries(entries, files: reportedFiles, bytes: reportedBytes)
    }

    private func scanDir(_ path: String, name: String, st dirStat: stat, depth: Int, ctx: DirContext,
                         isPackage: Bool, outermostPackage: Bool, category: FileCategory,
                         stats: ScanStats, limits: ScanLimits?) async -> FileNode {
        let node = FileNode(name: name, isDirectory: true, isPackage: isPackage, isHidden: ctx.hidden, category: category)
        applyDates(node, dirStat)
        node.fileID = dirStat.st_ino
        let ownBlocks = Int64(dirStat.st_blocks) * 512
        node.size = ownBlocks
        let inPackage = ctx.packageCategory != nil
        if !inPackage { stats.addBytes(category, size: ownBlocks, logical: 0) }
        stats.dirCount += 1

        /// A package counts as one item of its category.
        func countPackage() {
            guard outermostPackage else { return }
            let age = Categorizer.ageBucket(seconds: node.modified.timeIntervalSince1970, now: now)
            stats.addFile(category, ext: Categorizer.ext(of: name), age: age, size: node.size, logical: node.logicalSize)
        }

        let entriesRead: [(String, stat?)]
        var reportedFiles = 0
        var reportedBytes: Int64 = 0
        switch await list(path) {
        case .cancelled:
            node.isIncomplete = true
            countPackage()
            return node
        case .unreadable:
            limits?.unreadable = true
            countPackage()
            stats.inaccessibleCount += 1
            if stats.inaccessible.count < 1000 { stats.inaccessible.append(path) }
            return node
        case .entries(let e, let files, let bytes):
            entriesRead = e
            reportedFiles = files
            reportedBytes = bytes
        }
        var subdirs: [(String, stat)] = []
        var entries = 0
        var onlyDSStore = true
        var directFiles = 0
        var directBytes: Int64 = ownBlocks
        var folded = Folder()

        for (childName, info) in entriesRead {
            entries += 1
            if childName != ".DS_Store" { onlyDSStore = false }
            guard let cst = info else { continue }
            let type = cst.st_mode & S_IFMT
            if type == S_IFDIR {
                subdirs.append((childName, cst))
                continue
            }
            if type == S_IFREG && cst.st_nlink > 1 {
                let key = InodeKey(dev: cst.st_dev, ino: cst.st_ino)
                let full = path == "/" ? "/" + childName : path + "/" + childName
                let count = claimInode(key, path: full)
                if !count { continue }
            }
            let alloc = Int64(cst.st_blocks) * 512
            let logical = type == S_IFREG || type == S_IFLNK ? Int64(cst.st_size) : 0
            node.size += alloc
            node.logicalSize += logical
            node.fileCount += 1
            directFiles += 1
            directBytes += alloc
            stats.fileCount += 1
            let hidden = ctx.hidden || childName.hasPrefix(".")
            let ext = Categorizer.ext(of: childName)
            let cat = inPackage ? category : Categorizer.fileCategory(ext: ext, override: ctx.override)
            let age = Categorizer.ageBucket(seconds: TimeInterval(cst.st_mtimespec.tv_sec), now: now)
            if !inPackage { stats.addFile(cat, ext: ext, age: age, size: alloc, logical: logical) }
            if keep(alloc, logical) {
                let f = FileNode(name: childName, isDirectory: false, isHidden: hidden, category: cat)
                f.size = alloc
                f.logicalSize = logical
                applyDates(f, cst)
                node.attach(f)
            } else {
                node.smallSize += alloc
                node.smallLogicalSize += logical
                node.smallCount += 1
                if !inPackage { folded.add(FoldedEntry(category: cat, age: UInt8(age), ext: ext, size: alloc, logical: logical, count: 1)) }
            }
        }
        progress.record(files: directFiles - reportedFiles, bytes: directBytes - reportedBytes, path: path)

        if (entries == 0 || onlyDSStore) && !inPackage && !isPackage && stats.emptyDirs.count < ScanStats.maxListed {
            stats.emptyDirs.append(path)
        }

        // Child folders.
        var jobs: [(path: String, name: String, st: stat, info: ChildInfo)] = []
        jobs.reserveCapacity(subdirs.count)
        for (childName, cst) in subdirs {
            let childPath = path == "/" ? "/" + childName : path + "/" + childName
            if skip.contains(childPath) { continue }
            if !allowedDevs.contains(cst.st_dev) { continue } // another mount
            if let limits, let known = limits.known[childName] {
                let created = Self.seconds(cst.st_birthtimespec)
                if known.created == created, created.timeIntervalSince1970 > 0, known.ino == cst.st_ino || !hasStableIDs {
                    limits.reused.insert(childName)
                    continue
                }
            }
            let info = Self.childInfo(name: childName, parentName: name, parentPath: path, ctx: ctx)
            // Anything at the limit, and any package above it, is read later.
            if let limits, limits.stopDepth != .max, !inPackage, depth + 1 >= limits.stopDepth || info.isPackage {
                let unread = FileNode(name: childName, isDirectory: true, isPackage: info.isPackage, isHidden: info.ctx.hidden, category: info.category)
                applyDates(unread, cst)
                unread.fileID = cst.st_ino
                unread.size = Int64(cst.st_blocks) * 512
                unread.isIncomplete = true
                stats.count(unread, sign: 1, now: Date(timeIntervalSince1970: now))
                stats.dirCount += 1
                node.size += unread.size
                node.dirCount += 1
                node.isIncomplete = true
                node.attach(unread)
                limits.add(ScanUnit(path: childPath, name: childName, st: cst, info: info, level: depth + 1, placeholder: unread))
                continue
            }
            jobs.append((childPath, childName, cst, info))
        }

        var results = [FileNode?](repeating: nil, count: jobs.count)
        // Only the stop depth is passed on: known folders are those directly inside this one.
        let inner = limits.flatMap { $0.stopDepth == .max ? nil : $0 }
        // Fan out near the root, and anywhere else while there's spare capacity.
        // (Nested GCD apply loops shrink to one thread, so tasks are used instead.)
        if jobs.count > 1 && (depth < parallelDepth || reserve(jobs.count)) {
            let reserved = depth >= parallelDepth
            await withTaskGroup(of: (Int, FileNode, ScanStats).self) { group in
                for (i, j) in jobs.enumerated() {
                    group.addTask {
                        let local = ScanStats()
                        let child = await self.scanDir(j.path, name: j.name, st: j.st, depth: depth + 1, ctx: j.info.ctx,
                                                       isPackage: j.info.isPackage, outermostPackage: j.info.isPackage && !inPackage,
                                                       category: j.info.category, stats: local, limits: inner)
                        return (i, child, local)
                    }
                }
                for await (i, child, local) in group {
                    results[i] = child
                    stats.merge(local)
                    if reserved { release(1) }
                }
            }
        } else {
            for (i, j) in jobs.enumerated() {
                results[i] = await scanDir(j.path, name: j.name, st: j.st, depth: depth + 1, ctx: j.info.ctx,
                                           isPackage: j.info.isPackage, outermostPackage: j.info.isPackage && !inPackage,
                                           category: j.info.category, stats: stats, limits: inner)
            }
        }

        for case let child? in results {
            node.size += child.size
            node.logicalSize += child.logicalSize
            node.fileCount += child.fileCount
            node.dirCount += child.dirCount + 1
            if child.isIncomplete { node.isIncomplete = true }
            // Unread folders stay visible whatever their size, so they can be rescanned.
            if child.isIncomplete || keep(child.size, child.logicalSize) {
                node.attach(child)
            } else {
                node.smallSize += child.size
                node.smallLogicalSize += child.logicalSize
                node.smallCount += 1
                if !inPackage { folded.add(child, now: Date(timeIntervalSince1970: now)) }
            }
        }
        node.folded = folded.entries
        node.sortChildrenBySize()
        countPackage()
        return node
    }
}

/// Groups what is folded into a folder by category, age and file type.
struct Folder {
    private struct Key: Hashable { let category: FileCategory; let age: UInt8; let ext: String? }
    private var index: [Key: Int] = [:]
    private(set) var entries: [FoldedEntry] = []

    init(_ entries: [FoldedEntry] = []) { for e in entries { add(e) } }

    mutating func add(_ e: FoldedEntry) {
        let key = Key(category: e.category, age: e.age, ext: e.ext)
        if let i = index[key] {
            entries[i].size += e.size; entries[i].logical += e.logical; entries[i].count += e.count
        } else {
            index[key] = entries.count
            entries.append(e)
        }
    }

    /// Folds a whole folder or package.
    mutating func add(_ n: FileNode, now: Date) {
        if n.isItem {
            add(FoldedEntry(category: n.category, age: UInt8(Categorizer.ageBucket(n.modified, now: now)), ext: n.ext,
                            size: n.size, logical: n.logicalSize, count: 1))
            return
        }
        add(FoldedEntry(category: n.category, age: 0, ext: nil, size: n.ownSize, logical: 0, count: 0))
        for e in n.folded { add(e) }
        for c in n.children { add(c, now: now) }
    }
}
