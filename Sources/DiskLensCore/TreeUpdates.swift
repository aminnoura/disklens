import Foundation

/// What changed in a tree, for updating lists made from it.
public struct TreeChanges {
    public var removed: [FileNode] = []
    public var added: [FileNode] = []
    /// Still in place, with a different size.
    public var resized = Set<FileNode>()
    public init() {}
    public var isEmpty: Bool { removed.isEmpty && added.isEmpty && resized.isEmpty }

    public mutating func merge(_ o: TreeChanges) {
        removed += o.removed; added += o.added; resized.formUnion(o.resized)
    }
}

extension ScanResult {
    private func keeps(_ n: FileNode) -> Bool {
        threshold <= 0 || n.size >= threshold || n.logicalSize >= threshold
    }

    private func refreshCounts() {
        stats.fileCount = Int(root.fileCount)
        stats.dirCount = Int(root.dirCount) + 1
    }

    // MARK: Scanning in parts

    /// Puts finished parts of a scan in place of their unread folders.
    public func add(_ parts: [ScanPart]) -> TreeChanges {
        var changes = TreeChanges()
        var parents = Set<FileNode>()
        for part in parts {
            let old = part.placeholder, new = part.node
            // The user may have deleted the folder in the meantime.
            guard let parent = old.parent, old.root === root,
                  let i = parent.children.firstIndex(where: { $0 === old }) else { continue }
            stats.count(old, sign: -1, now: date)
            stats.merge(part.stats)
            new.parent = parent
            parent.children[i] = new
            old.parent = nil
            changes.removed.append(old)
            changes.added.append(new)
            parents.insert(parent)
            var a: FileNode? = parent
            while let n = a {
                n.size += new.size - old.size; n.logicalSize += new.logicalSize - old.logicalSize
                n.fileCount += new.fileCount - old.fileCount; n.dirCount += new.dirCount - old.dirCount
                changes.resized.insert(n)
                a = n.parent
            }
        }
        for p in parents {
            var a: FileNode? = p
            while let n = a { n.refreshIncomplete(); n.sortChildrenBySize(); a = n.parent }
        }
        refreshCounts()
        return changes
    }

    /// Call when every part has been added, or after stopping.
    public func finish(scannedBy scanner: DiskScanner) {
        wasCancelled = scanner.progress.isCancelled
        duration = Date().timeIntervalSince(date)
        links = scanner.links
        foldSmall(in: root, level: 0)
    }

    /// Unread folders are kept whatever their size. Once read, small ones are folded as in a normal scan.
    private func foldSmall(in folder: FileNode, level: Int) {
        guard level < 6, !folder.isPackage else { return }
        for c in folder.children where c.isFolder { foldSmall(in: c, level: level + 1) }
        let small = folder.children.filter { $0.isDirectory && !$0.isIncomplete && !keeps($0) }
        guard !small.isEmpty else { return }
        var folded = Folder(folder.folded)
        for c in small {
            folder.smallSize += c.size; folder.smallLogicalSize += c.logicalSize; folder.smallCount += 1
            folded.add(c, now: date)
            c.parent = nil
        }
        folder.folded = folded.entries
        folder.children.removeAll { $0.parent == nil }
    }

    // MARK: Following changes

    /// Folders of the tree that hold the given paths, without repeats.
    public func folders(holding paths: some Sequence<String>) -> [FileNode] {
        var out = Set<FileNode>()
        for p in paths { if let n = root.nearestFolder(to: p) { out.insert(n) } }
        return Array(out)
    }

    /// Subfolders of `folder` that don't need to be read again when it is refreshed.
    func known(in folder: FileNode) -> [String: FolderID] {
        Dictionary(folder.children.filter(\.isDirectory).map { ($0.name, FolderID(ino: $0.fileID, created: $0.created)) },
                   uniquingKeysWith: { a, _ in a })
    }

    /// Brings folders up to date with what was just read. Unchanged files keep their nodes.
    public func apply(_ updates: [FolderUpdate]) -> TreeChanges {
        var changes = TreeChanges()
        var reused: [String: Set<String>] = [:]
        for u in updates {
            guard let folder = root.descendant(atPath: u.path), folder.isDirectory else { continue }
            // If a subfolder went away since the folder was read, that is reported as another change.
            guard u.reused.isSubset(of: folder.children.map(\.name)) else { continue }
            reused[u.path] = u.reused
            changes.merge(apply(u, to: folder))
        }
        dropPaths(rereadIn: reused)
        for u in updates where reused[u.path] != nil {
            stats.emptyDirs.append(contentsOf: u.stats.emptyDirs.prefix(max(0, ScanStats.maxListed - stats.emptyDirs.count)))
            stats.inaccessible.append(contentsOf: u.stats.inaccessible.prefix(max(0, 1000 - stats.inaccessible.count)))
            stats.inaccessibleCount += u.stats.inaccessibleCount
        }
        refreshCounts()
        return changes
    }

    private func apply(_ u: FolderUpdate, to folder: FileNode) -> TreeChanges {
        let fresh = u.node
        let package = folder.isPackage && folder.enclosingPackage == nil ? folder : folder.enclosingPackage
        let ownSize = fresh.ownSize
        let oldOwnSize = folder.ownSize

        var oldByName: [String: FileNode] = [:]
        for c in folder.children { oldByName[c.name] = c }
        var children: [FileNode] = []
        var added: [FileNode] = []
        for c in folder.children where c.isDirectory && u.reused.contains(c.name) { children.append(c) }
        for c in fresh.children {
            if let old = oldByName[c.name], !old.isDirectory, !c.isDirectory, old.size == c.size,
               old.logicalSize == c.logicalSize, old.modified == c.modified, old.created == c.created {
                old.accessed = c.accessed
                children.append(old)
            } else {
                children.append(c)
                added.append(c)
            }
        }
        let kept = Set(children)
        let removed = folder.children.filter { !kept.contains($0) }
        folder.accessed = fresh.accessed
        // `fresh` counted everything except the reused subfolders.
        let kids = children.filter { $0.isDirectory && u.reused.contains($0.name) }
        let fileCount = kids.reduce(fresh.fileCount) { $0 + $1.fileCount }
        let dirCount = kids.reduce(fresh.dirCount) { $0 + $1.dirCount + 1 }
        if fileCount == folder.fileCount, dirCount == folder.dirCount, added.isEmpty, removed.isEmpty, ownSize == oldOwnSize, fresh.smallCount == folder.smallCount,
           fresh.smallSize == folder.smallSize, fresh.smallLogicalSize == folder.smallLogicalSize,
           package != nil || Folder.same(fresh.folded, folder.folded) {
            if folder !== package { folder.modified = fresh.modified }
            return TreeChanges()
        }

        // Totals by category: take away the old contents, add the new.
        if let package {
            stats.count(package, sign: -1, now: date)
        } else {
            stats.addBytes(folder.category, size: ownSize - oldOwnSize, logical: 0)
            for e in folder.folded { stats.count(e, sign: -1) }
            for e in fresh.folded { stats.count(e, sign: 1) }
            for c in removed { stats.count(c, sign: -1, now: date) }
            for c in added { stats.count(c, sign: 1, now: date) }
        }

        let before = (folder.size, folder.logicalSize, folder.fileCount, folder.dirCount)
        for c in removed { c.parent = nil }
        for c in added { c.parent = folder }
        folder.children = children
        folder.folded = fresh.folded
        folder.smallSize = fresh.smallSize; folder.smallLogicalSize = fresh.smallLogicalSize; folder.smallCount = fresh.smallCount
        folder.modified = fresh.modified
        folder.size = kids.reduce(fresh.size) { $0 + $1.size }
        folder.logicalSize = kids.reduce(fresh.logicalSize) { $0 + $1.logicalSize }
        folder.fileCount = fileCount
        folder.dirCount = dirCount
        folder.refreshIncomplete()
        folder.sortChildrenBySize()
        let delta = (folder.size - before.0, folder.logicalSize - before.1, folder.fileCount - before.2, folder.dirCount - before.3)

        var changes = TreeChanges()
        if package == nil { changes.removed = removed; changes.added = added }
        changes.resized.insert(folder)
        var a = folder.parent
        while let n = a {
            n.size += delta.0; n.logicalSize += delta.1; n.fileCount += delta.2; n.dirCount += delta.3
            n.refreshIncomplete()
            n.sortChildrenBySize()
            changes.resized.insert(n)
            a = n.parent
        }
        if let package {
            stats.count(package, sign: 1, now: date)
            // Lists show the package, not what's inside it.
            changes.resized = changes.resized.filter { $0 === package || !$0.isDescendant(of: package) }
        }
        return changes
    }

    /// Forgets listed paths in the parts of the tree that were read again.
    private func dropPaths(rereadIn reused: [String: Set<String>]) {
        // These lists can hold tens of thousands of paths, so compare hashes of their beginnings first.
        func extend(_ h: UInt64, _ byte: UInt8) -> UInt64 { (h ^ UInt64(byte)) &* 0x100_0000_01B3 }
        let start: UInt64 = 0xCBF2_9CE4_8422_2325
        var kept: [UInt64: Set<String>] = [:]
        for (path, names) in reused { kept[(path == "/" ? "" : path).utf8.reduce(start, extend)] = names }
        func wasReread(_ path: String) -> Bool {
            var h = start
            var last: (names: Set<String>, end: String.Index)?
            for i in path.utf8.indices {
                let byte = path.utf8[i]
                if byte == 0x2F, let names = kept[h] { last = (names, path.utf8.index(after: i)) }
                h = extend(h, byte)
            }
            if kept[h] != nil { return true }
            guard let last else { return false }
            return !last.names.contains(String(path[last.end...].prefix { $0 != "/" }))
        }
        stats.emptyDirs.removeAll(where: wasReread)
        let before = stats.inaccessible.count
        stats.inaccessible.removeAll(where: wasReread)
        stats.inaccessibleCount = max(0, stats.inaccessibleCount - (before - stats.inaccessible.count))
    }
}

extension Folder {
    static func same(_ a: [FoldedEntry], _ b: [FoldedEntry]) -> Bool {
        guard a.count == b.count else { return false }
        return a == b || a.allSatisfy(b.contains)
    }
}

extension DiskScanner {
    /// Reads the direct contents of several folders again, a few at a time.
    public func refresh(_ folders: [ScanResult.RefreshRequest]) async -> [FolderUpdate] {
        await withTaskGroup(of: FolderUpdate?.self) { group in
            var out: [FolderUpdate] = []
            var rest = folders[...]
            func next() {
                guard let f = rest.popFirst() else { return }
                group.addTask { await self.refresh(f.path, known: f.known) }
            }
            for _ in 0..<8 { next() }
            for await u in group {
                if let u { out.append(u) }
                next()
            }
            return out
        }
    }
}

extension ScanResult {
    /// What `DiskScanner.refresh` needs to know about a folder.
    public struct RefreshRequest: Sendable {
        public let path: String
        let known: [String: FolderID]
    }

    public func refreshRequest(for folder: FileNode) -> RefreshRequest {
        RefreshRequest(path: folder.path, known: known(in: folder))
    }
}
