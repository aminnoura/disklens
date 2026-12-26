import Foundation

/// Files too small to keep as nodes, grouped so their folder can be recounted exactly.
struct FoldedEntry: Equatable, Sendable {
    var category: FileCategory
    var age: UInt8
    /// Nil for bytes without a file type (folder metadata).
    var ext: String?
    var size: Int64
    var logical: Int64
    var count: Int32
}

/// One retained file, package or folder in the scanned tree.
///
/// Items smaller than the scan's detail threshold are not kept as nodes; their
/// bytes are folded into the parent's `smallSize` so every total stays exact.
public final class FileNode: Identifiable, Hashable, @unchecked Sendable {
    public let name: String
    public internal(set) weak var parent: FileNode?
    public let isDirectory: Bool
    public let isPackage: Bool
    public let isHidden: Bool
    public var category: FileCategory

    /// Allocated (on-disk) bytes including everything below.
    public var size: Int64 = 0
    /// Logical (apparent) bytes including everything below.
    public var logicalSize: Int64 = 0
    /// Bytes of children that were too small to keep as nodes.
    public var smallSize: Int64 = 0
    public var smallLogicalSize: Int64 = 0
    public var smallCount: Int32 = 0
    /// Files below this node (all of them, not only retained ones).
    public var fileCount: Int32 = 0
    /// Folders below this node (excluding itself).
    public var dirCount: Int32 = 0

    public var modified: Date = .distantPast
    public var created: Date = .distantPast
    public var accessed: Date = .distantPast
    /// Spotlight "last used" date (filled in for applications).
    public var lastUsed: Date = .distantPast

    /// True when the scan was stopped before everything below was read, so sizes are lower bounds.
    public internal(set) var isIncomplete = false

    public var children: [FileNode] = []
    /// What `smallSize` is made of. Empty inside packages, which count as one item.
    var folded: [FoldedEntry] = []
    /// File system identity of a folder, to tell it from another one with the same name.
    var fileID: UInt64 = 0

    private static let pathLock = NSRecursiveLock()
    private var cachedPath: String?

    public init(name: String, isDirectory: Bool, isPackage: Bool = false, isHidden: Bool = false, category: FileCategory = .other) {
        self.name = name
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.isHidden = isHidden
        self.category = category
    }

    public var id: ObjectIdentifier { ObjectIdentifier(self) }
    public static func == (a: FileNode, b: FileNode) -> Bool { a === b }
    public func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }

    public func attach(_ child: FileNode) {
        child.parent = self
        children.append(child)
    }

    public var path: String {
        Self.pathLock.lock(); defer { Self.pathLock.unlock() }
        if let p = cachedPath { return p }
        let p: String
        if let parent {
            let pp = parent.path
            p = pp.hasSuffix("/") ? pp + name : pp + "/" + name
        } else {
            p = name
        }
        cachedPath = p
        return p
    }

    public var parentPath: String { parent?.path ?? "" }
    public var url: URL { URL(fileURLWithPath: path, isDirectory: isDirectory) }
    public var ext: String { (isDirectory && !isPackage) ? "" : Categorizer.ext(of: name) }
    /// Files and packages are "items" (what lists show); plain folders are not.
    public var isItem: Bool { !isDirectory || isPackage }
    public var isFolder: Bool { isDirectory && !isPackage }
    public var lastActivity: Date { max(modified, accessed) }
    public var itemCount: Int { Int(fileCount) + Int(dirCount) }

    public var kindName: String {
        if isPackage { return category == .apps ? "Application" : "\(category.title) package" }
        if isDirectory { return "Folder" }
        return category.title
    }

    public func size(logical: Bool) -> Int64 { logical ? logicalSize : size }
    public func smallBytes(logical: Bool) -> Int64 { logical ? smallLogicalSize : smallSize }

    public var depth: Int {
        var d = 0, n = parent
        while let x = n { d += 1; n = x.parent }
        return d
    }

    /// Root first, self last.
    public var lineage: [FileNode] {
        var out: [FileNode] = [self]
        var n = parent
        while let x = n { out.append(x); n = x.parent }
        return out.reversed()
    }

    public var root: FileNode {
        var n = self
        while let p = n.parent { n = p }
        return n
    }

    public func isDescendant(of other: FileNode) -> Bool {
        var n = parent
        while let x = n {
            if x === other { return true }
            n = x.parent
        }
        return false
    }

    /// The outermost package this node lives inside, if any.
    public var enclosingPackage: FileNode? {
        var found: FileNode?
        var n = parent
        while let x = n {
            if x.isPackage { found = x }
            n = x.parent
        }
        return found
    }

    /// Finds a retained descendant by absolute path.
    public func descendant(atPath target: String) -> FileNode? {
        let base = path
        if target == base { return self }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard target.hasPrefix(prefix) else { return nil }
        var node = self
        for comp in target.dropFirst(prefix.count).split(separator: "/") {
            guard let next = node.children.first(where: { $0.name == comp }) else { return nil }
            node = next
        }
        return node
    }

    /// The deepest retained folder on the way to `target`, which may no longer exist.
    public func nearestFolder(to target: String) -> FileNode? {
        let base = path
        if target == base { return self }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard target.hasPrefix(prefix) else { return nil }
        var node = self
        for comp in target.dropFirst(prefix.count).split(separator: "/") {
            guard let next = node.children.first(where: { $0.isDirectory && $0.name == comp }) else { break }
            node = next
        }
        return node
    }

    /// Visits every item (file or outermost package) below this node.
    public func forEachItem(_ body: (FileNode) -> Void) {
        var stack: [FileNode] = [self]
        while let n = stack.popLast() {
            if n.isItem { body(n); continue }
            stack.append(contentsOf: n.children)
        }
    }

    /// Bytes of files directly inside this folder (not in retained subfolders).
    public var directSize: Int64 {
        size - children.reduce(0) { $0 + ($1.isFolder ? $1.size : 0) }
    }

    /// Space taken by the folder itself, without anything in it.
    var ownSize: Int64 { size - smallSize - children.reduce(0) { $0 + $1.size } }

    /// Recomputes `isIncomplete` for a folder that was itself fully listed.
    func refreshIncomplete() {
        isIncomplete = children.contains { $0.isIncomplete }
    }

    func sortChildrenBySize() {
        children.sort { $0.size > $1.size }
    }
}
