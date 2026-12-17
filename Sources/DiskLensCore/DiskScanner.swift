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

    public init() {}

    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    public func snapshot() -> Snapshot { lock.lock(); defer { lock.unlock() }; return snap }

    func record(files: Int, bytes: Int64, path: String) {
        lock.lock()
        snap.files += files; snap.dirs += 1; snap.bytes += bytes; snap.currentPath = path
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

private struct InodeKey: Hashable { let dev: Int32; let ino: UInt64 }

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
    /// Hard-linked inode -> path of the link that was counted.
    private var inodeOwners: [InodeKey: String] = [:]
    /// Set while rescanning one folder: links owned inside it may be recounted.
    private var subtreePrefix: String?
    private var inodeOwnersClaimed = Set<InodeKey>()

    /// - Parameter threshold: files and folders smaller than this are folded into their parent.
    public init(rootPath: String, threshold: Int64, progress: ScanProgress = ScanProgress(), parallelDepth: Int = 3) {
        let root = rootPath.count > 1 && rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        self.rootPath = root
        self.threshold = threshold
        self.progress = progress
        self.now = Date().timeIntervalSince1970
        self.parallelDepth = parallelDepth
        var devs = Set<Int32>()
        var st = stat()
        if lstat(root, &st) == 0 { devs.insert(st.st_dev) }
        if root == "/" {
            // The data volume is firmlinked into "/"; count it once, via "/".
            if lstat("/System/Volumes/Data", &st) == 0 { devs.insert(st.st_dev) }
            skip = ["/System/Volumes", "/Volumes", "/dev", "/.nofollow", "/.resolve", "/.vol", "/net", "/home", "/Network"]
        } else {
            skip = []
        }
        allowedDevs = devs
    }

    // MARK: Public entry points

    /// Scans the whole root. Work is spread over all cores.
    public func scan() async -> ScanResult {
        let start = Date()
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
                                 category: info.category, stats: stats)
        } else {
            root = FileNode(name: rootPath, isDirectory: true)
            stats.inaccessible.append(rootPath); stats.inaccessibleCount += 1
        }
        root.parent = nil
        return ScanResult(rootPath: rootPath, root: root, stats: stats, date: start,
                          duration: Date().timeIntervalSince(start), threshold: threshold,
                          wasCancelled: progress.isCancelled)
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
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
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
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let stats = ScanStats()
        setSubtree(prefixOf(path))
        defer { setSubtree(nil) }
        let node = await scanDir(path, name: (path as NSString).lastPathComponent, st: st, depth: parallelDepth - 1,
                           ctx: info.ctx, isPackage: info.isPackage, outermostPackage: outermost,
                           category: info.category, stats: stats)
        return (node, stats)
    }

    private func setSubtree(_ prefix: String?) {
        inodeLock.lock(); subtreePrefix = prefix; inodeOwnersClaimed = []; inodeLock.unlock()
    }

    /// Decides whether a hard-linked file is counted here (each inode is counted once).
    private func claimInode(_ key: InodeKey, path full: String) -> Bool {
        inodeLock.lock(); defer { inodeLock.unlock() }
        if inodeOwnersClaimed.contains(key) { return false } // already counted during this rescan
        if let owner = inodeOwners[key] {
            guard let pre = subtreePrefix, owner.hasPrefix(pre) else { return false }
            inodeOwnersClaimed.insert(key) // the old count goes away with the old subtree
            inodeOwners[key] = full
            return true
        }
        inodeOwners[key] = full
        if subtreePrefix != nil { inodeOwnersClaimed.insert(key) }
        return true
    }

    private func prefixOf(_ p: String) -> String { p.hasSuffix("/") ? p : p + "/" }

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

    private func scanDir(_ path: String, name: String, st dirStat: stat, depth: Int, ctx: DirContext,
                         isPackage: Bool, outermostPackage: Bool, category: FileCategory,
                         stats: ScanStats) async -> FileNode {
        let node = FileNode(name: name, isDirectory: true, isPackage: isPackage, isHidden: ctx.hidden, category: category)
        applyDates(node, dirStat)
        let ownBlocks = Int64(dirStat.st_blocks) * 512
        node.size = ownBlocks
        let inPackage = ctx.packageCategory != nil
        if !inPackage { stats.addBytes(category, size: ownBlocks, logical: 0) }
        stats.dirCount += 1

        if progress.isCancelled { return node }

        guard let dir = opendir(path) else {
            stats.inaccessibleCount += 1
            if stats.inaccessible.count < 1000 { stats.inaccessible.append(path) }
            return node
        }
        let fd = dirfd(dir)
        var subdirs: [(String, stat)] = []
        var entries = 0
        var onlyDSStore = true
        var directFiles = 0
        var directBytes: Int64 = ownBlocks

        while let ent = readdir(dir) {
            var cst = stat()
            let (childName, ok): (String, Bool) = withUnsafePointer(to: &ent.pointee.d_name) { tuple in
                tuple.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cname in
                    if cname[0] == 46 /* . */ && (cname[1] == 0 || (cname[1] == 46 && cname[2] == 0)) {
                        return ("", false)
                    }
                    let ok = fstatat(fd, cname, &cst, AT_SYMLINK_NOFOLLOW) == 0
                    return (String(cString: cname), ok)
                }
            }
            if childName.isEmpty { continue }
            entries += 1
            if childName != ".DS_Store" { onlyDSStore = false }
            guard ok else { continue }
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
            if !inPackage {
                let age = Categorizer.ageBucket(seconds: TimeInterval(cst.st_mtimespec.tv_sec), now: now)
                stats.addFile(cat, ext: ext, age: age, size: alloc, logical: logical)
            }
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
            }
        }
        closedir(dir)
        progress.record(files: directFiles, bytes: directBytes, path: path)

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
            let info = Self.childInfo(name: childName, parentName: name, parentPath: path, ctx: ctx)
            jobs.append((childPath, childName, cst, info))
        }

        var results = [FileNode?](repeating: nil, count: jobs.count)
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
                                                       category: j.info.category, stats: local)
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
                                           category: j.info.category, stats: stats)
            }
        }

        for case let child? in results {
            node.size += child.size
            node.logicalSize += child.logicalSize
            node.fileCount += child.fileCount
            node.dirCount += child.dirCount + 1
            if keep(child.size, child.logicalSize) {
                node.attach(child)
            } else {
                node.smallSize += child.size
                node.smallLogicalSize += child.logicalSize
                node.smallCount += 1
            }
        }
        node.sortChildrenBySize()

        // A package counts as one item of its category.
        if outermostPackage {
            let age = Categorizer.ageBucket(seconds: node.modified.timeIntervalSince1970, now: now)
            stats.addFile(category, ext: Categorizer.ext(of: name), age: age, size: node.size, logical: node.logicalSize)
        }
        return node
    }
}
