import Foundation

/// Size and count totals.
public struct Agg: Codable, Sendable, Equatable {
    public var size: Int64 = 0
    public var logical: Int64 = 0
    public var count: Int = 0
    public init(size: Int64 = 0, logical: Int64 = 0, count: Int = 0) {
        self.size = size; self.logical = logical; self.count = count
    }
    public func bytes(logical l: Bool) -> Int64 { l ? logical : size }
    mutating func add(_ o: Agg) { size += o.size; logical += o.logical; count += o.count }
    mutating func subtract(size s: Int64, logical l: Int64, count c: Int) {
        size = max(0, size - s); logical = max(0, logical - l); count = max(0, count - c)
    }
}

/// Exact totals collected during the scan, including files too small to keep as nodes.
public final class ScanStats: Codable, @unchecked Sendable {
    static let catCount = FileCategory.allCases.count
    public static let maxListed = 50_000

    /// Indexed by `FileCategory.rawValue`.
    public var byCategory: [Agg]
    public var byExt: [[String: Agg]]
    /// [category][age bucket], by modification date.
    public var byAge: [[Agg]]
    public var emptyDirs: [String] = []
    public var inaccessible: [String] = []
    public var inaccessibleCount = 0
    public var fileCount = 0
    public var dirCount = 0

    public init() {
        byCategory = Array(repeating: Agg(), count: Self.catCount)
        byExt = Array(repeating: [:], count: Self.catCount)
        byAge = Array(repeating: Array(repeating: Agg(), count: 5), count: Self.catCount)
    }

    public func category(_ c: FileCategory) -> Agg { byCategory[c.rawValue] }
    public func extensions(_ c: FileCategory) -> [String: Agg] { byExt[c.rawValue] }
    public func ages(_ c: FileCategory) -> [Agg] { byAge[c.rawValue] }

    public var totalSize: Int64 { byCategory.reduce(0) { $0 + $1.size } }
    public var totalLogical: Int64 { byCategory.reduce(0) { $0 + $1.logical } }

    @inline(__always)
    func addFile(_ c: FileCategory, ext: String, age: Int, size: Int64, logical: Int64) {
        let i = c.rawValue
        byCategory[i].size += size; byCategory[i].logical += logical; byCategory[i].count += 1
        byExt[i][ext, default: Agg()].size += size
        byExt[i][ext, default: Agg()].logical += logical
        byExt[i][ext, default: Agg()].count += 1
        byAge[i][age].size += size; byAge[i][age].logical += logical; byAge[i][age].count += 1
    }

    /// Bytes that belong to a category but have no file type (folder metadata).
    @inline(__always)
    func addBytes(_ c: FileCategory, size: Int64, logical: Int64) {
        byCategory[c.rawValue].size += size
        byCategory[c.rawValue].logical += logical
    }

    /// Adds (`sign` 1) or takes away (`sign` -1) a node and everything below it, outside packages.
    func count(_ n: FileNode, sign: Int64, now: Date) {
        if n.isItem {
            tally(n.category, ext: n.ext, age: Categorizer.ageBucket(n.modified, now: now),
                  size: sign * n.size, logical: sign * n.logicalSize, count: Int(sign))
            return
        }
        addBytes(n.category, size: sign * n.ownSize, logical: 0)
        for e in n.folded { count(e, sign: sign) }
        for c in n.children { count(c, sign: sign, now: now) }
    }

    func count(_ e: FoldedEntry, sign: Int64) {
        if let ext = e.ext {
            tally(e.category, ext: ext, age: Int(e.age), size: sign * e.size, logical: sign * e.logical, count: Int(sign) * Int(e.count))
        } else {
            addBytes(e.category, size: sign * e.size, logical: sign * e.logical)
        }
    }

    func tally(_ c: FileCategory, ext: String, age: Int, size: Int64, logical: Int64, count: Int) {
        let i = c.rawValue, change = Agg(size: size, logical: logical, count: count)
        byCategory[i].add(change)
        byAge[i][age].add(change)
        var a = byExt[i][ext] ?? Agg()
        a.add(change)
        byExt[i][ext] = a == Agg() ? nil : a
    }

    func subtract(_ c: FileCategory, ext: String?, age: Int?, size: Int64, logical: Int64, count: Int) {
        let i = c.rawValue
        byCategory[i].subtract(size: size, logical: logical, count: count)
        if let ext, var a = byExt[i][ext] {
            a.subtract(size: size, logical: logical, count: count)
            byExt[i][ext] = a.count == 0 && a.size == 0 ? nil : a
        }
        if let age { byAge[i][age].subtract(size: size, logical: logical, count: count) }
    }

    func merge(_ o: ScanStats) {
        for i in 0..<Self.catCount {
            byCategory[i].add(o.byCategory[i])
            for (k, v) in o.byExt[i] { byExt[i][k, default: Agg()].add(v) }
            for b in 0..<5 { byAge[i][b].add(o.byAge[i][b]) }
        }
        if emptyDirs.count < Self.maxListed { emptyDirs.append(contentsOf: o.emptyDirs.prefix(Self.maxListed - emptyDirs.count)) }
        if inaccessible.count < 1000 { inaccessible.append(contentsOf: o.inaccessible.prefix(1000 - inaccessible.count)) }
        inaccessibleCount += o.inaccessibleCount
        fileCount += o.fileCount
        dirCount += o.dirCount
    }

    func dropPaths(under path: String) {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        emptyDirs.removeAll { $0 == path || $0.hasPrefix(prefix) }
    }
}

/// The outcome of one scan.
public final class ScanResult: @unchecked Sendable {
    public let rootPath: String
    public let root: FileNode
    public let stats: ScanStats
    public let date: Date
    public internal(set) var duration: TimeInterval
    public let threshold: Int64
    public internal(set) var wasCancelled: Bool
    /// Where this scan stands in the system's log of file changes. Nil when it can't be followed.
    public var checkpoint: ChangeCheckpoint?
    /// False for scans saved by version 1.0, which don't say what small files were folded away.
    public internal(set) var isExact = true
    /// Which path each hard-linked file was counted at.
    var links = LinkTable()

    public init(rootPath: String, root: FileNode, stats: ScanStats, date: Date, duration: TimeInterval, threshold: Int64, wasCancelled: Bool) {
        self.rootPath = rootPath; self.root = root; self.stats = stats; self.date = date
        self.duration = duration; self.threshold = threshold; self.wasCancelled = wasCancelled
    }

    /// Detaches a node after it was deleted, keeping all totals consistent.
    public func remove(_ node: FileNode) {
        guard let parent = node.parent else { return }
        if let i = parent.children.firstIndex(where: { $0 === node }) { parent.children.remove(at: i) }
        let dirDelta = node.dirCount + (node.isDirectory ? 1 : 0)
        let fileDelta = node.isDirectory ? node.fileCount : 1
        var a: FileNode? = parent
        while let n = a {
            n.size -= node.size; n.logicalSize -= node.logicalSize
            n.fileCount -= fileDelta; n.dirCount -= dirDelta
            n.refreshIncomplete()
            a = n.parent
        }
        let now = Date()
        if isExact {
            if let pkg = node.enclosingPackage {
                stats.tally(pkg.category, ext: pkg.ext, age: Categorizer.ageBucket(pkg.modified, now: date),
                            size: -node.size, logical: -node.logicalSize, count: 0)
            } else {
                stats.count(node, sign: -1, now: date)
            }
        } else if let pkg = node.enclosingPackage {
            stats.subtract(pkg.category, ext: nil, age: nil, size: node.size, logical: node.logicalSize, count: 0)
        } else if node.isItem {
            stats.subtract(node.category, ext: node.ext, age: Categorizer.ageBucket(node.modified, now: now),
                           size: node.size, logical: node.logicalSize, count: 1)
        } else {
            var s: Int64 = 0, l: Int64 = 0, c = 0
            node.forEachItem { it in
                stats.subtract(it.category, ext: it.ext, age: Categorizer.ageBucket(it.modified, now: now),
                               size: it.size, logical: it.logicalSize, count: 1)
                s += it.size; l += it.logicalSize; c += 1
            }
            stats.subtract(node.category, ext: nil, age: nil, size: node.size - s, logical: node.logicalSize - l,
                           count: max(0, Int(node.fileCount) - c))
        }
        stats.fileCount = max(0, stats.fileCount - Int(fileDelta))
        stats.dirCount = max(0, stats.dirCount - Int(dirDelta))
        stats.dropPaths(under: node.path)
        node.parent = nil
    }

    /// Swaps a folder for a freshly scanned copy of it.
    public func replace(_ old: FileNode, with new: FileNode, stats newStats: ScanStats) {
        guard let parent = old.parent else { return }
        let package = isExact ? old.enclosingPackage : nil
        remove(old)
        if let package {
            stats.tally(package.category, ext: package.ext, age: Categorizer.ageBucket(package.modified, now: date),
                        size: new.size, logical: new.logicalSize, count: 0)
        }
        parent.attach(new)
        parent.sortChildrenBySize()
        var a: FileNode? = parent
        while let n = a {
            n.size += new.size; n.logicalSize += new.logicalSize
            n.fileCount += new.fileCount; n.dirCount += new.dirCount + 1
            n.refreshIncomplete()
            a = n.parent
        }
        stats.merge(newStats)
    }
}

/// Flat lists derived from the tree.
public final class ScanIndex: @unchecked Sendable {
    /// Files and outermost packages.
    public let items: [FileNode]
    /// Plain folders (excluding the root).
    public let folders: [FileNode]
    public let byCategory: [FileCategory: [FileNode]]

    private init(items: [FileNode], folders: [FileNode], byCategory: [FileCategory: [FileNode]]) {
        self.items = items; self.folders = folders; self.byCategory = byCategory
    }

    private static func collect(_ nodes: [FileNode], items: inout [FileNode], folders: inout [FileNode]) {
        var stack = nodes
        while let n = stack.popLast() {
            if n.isItem { items.append(n); continue }
            folders.append(n)
            stack.append(contentsOf: n.children)
        }
    }

    /// The same lists after some changes, without walking and sorting the whole tree again.
    public func applying(_ changes: TreeChanges, root: FileNode) -> ScanIndex {
        var oldItems: [FileNode] = [], oldFolders: [FileNode] = []
        Self.collect(changes.removed, items: &oldItems, folders: &oldFolders)
        var newItems: [FileNode] = [], newFolders: [FileNode] = []
        Self.collect(changes.added.filter { $0.root === root }, items: &newItems, folders: &newFolders)
        for n in changes.resized {
            if n.isItem { oldItems.append(n) } else { oldFolders.append(n) }
            guard n !== root, n.root === root else { continue }
            if n.isItem { newItems.append(n) } else { newFolders.append(n) }
        }
        func merge(_ list: [FileNode], drop: [FileNode], add: [FileNode]) -> [FileNode] {
            if drop.isEmpty && add.isEmpty { return list }
            let fresh = Array(Set(add)).sorted { $0.size > $1.size }
            // Anything being added is dropped first, so nothing can be listed twice.
            let gone = Set((drop + fresh).map(ObjectIdentifier.init))
            var out: [FileNode] = []
            out.reserveCapacity(list.count + fresh.count)
            var i = 0
            for n in list where !gone.contains(ObjectIdentifier(n)) {
                while i < fresh.count, fresh[i].size >= n.size { out.append(fresh[i]); i += 1 }
                out.append(n)
            }
            out.append(contentsOf: fresh[i...])
            return out
        }
        var categories = byCategory
        let gone = Dictionary(grouping: oldItems, by: \.category), fresh = Dictionary(grouping: newItems, by: \.category)
        for c in Set(gone.keys).union(fresh.keys) {
            let list = merge(categories[c] ?? [], drop: gone[c] ?? [], add: fresh[c] ?? [])
            categories[c] = list.isEmpty ? nil : list
        }
        return ScanIndex(items: merge(items, drop: oldItems, add: newItems),
                         folders: merge(folders, drop: oldFolders, add: newFolders), byCategory: categories)
    }

    public init(root: FileNode) {
        var items: [FileNode] = []
        var folders: [FileNode] = []
        Self.collect(root.children, items: &items, folders: &folders)
        items.sort { $0.size > $1.size }
        folders.sort { $0.size > $1.size }
        self.items = items
        self.folders = folders
        self.byCategory = Dictionary(grouping: items, by: { $0.category })
    }
}
