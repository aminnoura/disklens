import Foundation

/// A photo, video or related file on an iPhone or iPad.
public struct PhotoItem: Sendable, Hashable {
    /// Given by the device, and never used for another file while it is connected.
    public let id: String
    public let folders: [String]
    public let name: String
    public let size: Int64
    public let modified: Date
    public let created: Date
    /// Files with the same group are parts of one photo, such as an edit or the video of a Live Photo.
    public let group: String?

    public init(id: String, folders: [String], name: String, size: Int64, modified: Date, created: Date, group: String? = nil) {
        self.id = id; self.folders = folders; self.name = name; self.size = size
        self.modified = modified; self.created = created; self.group = group
    }
}

/// What an iPhone lets other programs do with its photos. All calls block.
public protocol PhotoDevice: AnyObject, Sendable {
    /// Nil when stopped. `progress` gets a value from 0 to 1.
    func items(isStopped: @escaping PhoneFiles.Stop, progress: (Double) -> Void) throws -> [PhotoItem]?
    /// Writes the original file to `folder/name`, which doesn't exist yet.
    func download(_ id: String, to folder: URL, name: String, isStopped: @escaping PhoneFiles.Stop) throws
    func read(_ id: String, offset: Int64, length: Int64) throws -> Data
    /// Returns those that were deleted.
    func delete(_ ids: [String], isStopped: @escaping PhoneFiles.Stop) throws -> Set<String>
}

/// The part that is the same for Android phones and iPhones.
public protocol PhoneStore: Sendable {
    func copyToMac(_ path: String, into folder: URL, isStopped: @escaping PhoneFiles.Stop, started: (URL) -> Void) throws -> URL
    func delete(_ paths: [String], emptyFolders: Set<String>, isStopped: @escaping PhoneFiles.Stop, progress: (Int) -> Void) -> [PhoneFiles.Outcome]
}

extension PhoneFiles: PhoneStore {}

/// The files found on an iPhone, by path.
public final class PhotoLibrary: @unchecked Sendable {
    public static let rootPath = "/Photos"
    /// Files by path. Never changes after `init`.
    let files: [String: PhotoItem]
    private let paths: [String]
    private let families: [String: [String]]

    public init(_ items: [PhotoItem]) {
        var files: [String: PhotoItem] = [:], paths: [String] = []
        for item in items {
            let folder = ([Self.rootPath] + item.folders.map(Self.clean)).joined(separator: "/")
            let name = PhoneFiles.freeName(Self.clean(item.name)) { files[folder + "/" + $0] != nil }
            files[folder + "/" + name] = item
            paths.append(folder + "/" + name)
        }
        self.files = files
        self.paths = paths.sorted()
        families = Self.families(files)
    }

    private static func clean(_ name: String) -> String {
        let n = name.replacingOccurrences(of: "/", with: ":")
        return n.isEmpty || n == "." || n == ".." ? "_" : n
    }

    /// "IMG_1234.HEIC", "IMG_1234.MOV", "IMG_1234.AAE" and the edited "IMG_E1234.HEIC" belong to one photo.
    static func baseName(_ path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        var base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.uppercased()
        if let r = base.range(of: #"^IMG_[EO](?=\d)"#, options: .regularExpression) { base.replaceSubrange(r, with: "IMG_") }
        return folder + "/" + base
    }

    private static func families(_ files: [String: PhotoItem]) -> [String: [String]] {
        // Two files are related when they share a name or a group, also through a third one.
        var parent: [String: String] = [:]
        func top(_ k: String) -> String {
            var k = k
            while let p = parent[k], p != k { k = p }
            return k
        }
        for (path, item) in files {
            let a = top("n" + baseName(path))
            if let g = item.group { let b = top("g" + g); if a != b { parent[b] = a } }
        }
        return Dictionary(grouping: files.keys) { top("n" + baseName($0)) }
            .values.reduce(into: [:]) { out, list in for p in list { out[p] = list.sorted() } }
    }

    /// The file itself and every other part of the same photo.
    public func family(of path: String) -> [String] { families[path] ?? [path] }

    /// All files at or below a path.
    func below(_ path: String) -> [String] { files[path] != nil ? [path] : paths.filter { $0.hasPrefix(path + "/") } }

    /// Parts of photos in the selection that aren't selected themselves. An iPhone removes them together.
    public func missingParts(_ selection: [String]) -> [String] {
        let chosen = Set(selection.flatMap(below))
        return Set(chosen.flatMap(family)).subtracting(chosen).sorted()
    }

    /// The same kind of result as a scan of a disk.
    public func result(root: String, started: Date) -> ScanResult {
        let tree = PhoneTree(rootPath: Self.rootPath, threshold: 0, now: started)
        func add(_ mode: String, _ size: Int64, _ date: Date, _ path: String) {
            let seconds = date == .distantPast ? 0 : Int(date.timeIntervalSince1970)
            tree.add(record: "\(mode)|\(size)|\((size + 511) / 512)|\(seconds)|.\(path.dropFirst(Self.rootPath.count))\n")
        }
        // Folders have no date of their own, so they get that of their newest file.
        var folders: [String: Date] = [Self.rootPath: .distantPast]
        for p in paths {
            var folder = (p as NSString).deletingLastPathComponent
            while folder.count >= Self.rootPath.count {
                folders[folder] = max(folders[folder] ?? .distantPast, files[p]!.modified)
                folder = (folder as NSString).deletingLastPathComponent
            }
        }
        for f in folders.keys.sorted(by: { $0.count < $1.count }) { add("41ed", 0, folders[f]!, f) }
        for p in paths { add("81a4", files[p]!.size, files[p]!.modified, p) }
        let (node, stats) = tree.finish(unreadable: [])
        for p in paths { node.descendant(atPath: p)?.created = files[p]!.created }
        return ScanResult(rootPath: root, root: node, stats: stats, date: started, duration: Date().timeIntervalSince(started),
                          threshold: 0, wasCancelled: false)
    }
}

/// Copies and deletes photos on an iPhone. All calls block.
public struct IPhoneFiles: PhoneStore {
    private let device: PhotoDevice
    private let library: PhotoLibrary
    public init(device: PhotoDevice, library: PhotoLibrary) { self.device = device; self.library = library }

    public func copyToMac(_ path: String, into folder: URL, isStopped: @escaping PhoneFiles.Stop = { false }, started: (URL) -> Void = { _ in }) throws -> URL {
        let files = library.below(path)
        guard !files.isEmpty else { throw PhoneError.failed("It is no longer on the iPhone.") }
        let fm = FileManager.default
        // Unfinished copies stay in a hidden folder that is removed again.
        let temp = folder.appendingPathComponent(".DiskLens-copy-" + UUID().uuidString.prefix(8))
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        started(temp)
        let name = (path as NSString).lastPathComponent
        for file in files {
            if isStopped() { throw PhoneError.failed("Stopped.") }
            let item = library.files[file]!
            let to = temp.appendingPathComponent(name + file.dropFirst(path.count))
            let parent = to.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try device.download(item.id, to: parent, name: to.lastPathComponent, isStopped: isStopped)
            if isStopped() { throw PhoneError.failed("Stopped.") }
            guard let size = try? fm.attributesOfItem(atPath: to.path)[.size] as? Int64, size == item.size else {
                throw PhoneError.failed("“\(to.lastPathComponent)” didn't arrive completely.")
            }
            var dates: [FileAttributeKey: Any] = [:]
            if item.modified > .distantPast { dates[.modificationDate] = item.modified }
            if item.created > .distantPast { dates[.creationDate] = item.created }
            try? fm.setAttributes(dates, ofItemAtPath: to.path)
        }
        let target = folder.appendingPathComponent(PhoneFiles.freeName(name) { fm.fileExists(atPath: folder.appendingPathComponent($0).path) })
        try fm.moveItem(at: temp.appendingPathComponent(name), to: target) // fails if something took the name meanwhile
        return target
    }

    /// Deletes the photos whose copies match, once every part of them was copied.
    public func deleteCopied(_ copies: [(path: String, copy: URL)], isStopped: @escaping PhoneFiles.Stop = { false }, progress: (Int) -> Void = { _ in }) -> [PhoneFiles.Outcome] {
        var same = Set<String>(), done = 0, lost: String?
        for (path, copy) in copies {
            progress(done); done += 1
            for file in library.below(path) where lost == nil && !isStopped() {
                let local = file == path ? copy : copy.appendingPathComponent(String(file.dropFirst(path.count + 1)))
                do { if try matches(library.files[file]!, local, isStopped: isStopped) { same.insert(file) } } catch { lost = error.localizedDescription }
            }
            PhoneFiles.flush(copy)
        }
        let complete = same.filter { library.family(of: $0).allSatisfy(same.contains) }
        let gone = remove(complete.sorted(), isStopped: isStopped)
        return copies.map { path, _ in
            let files = library.below(path)
            if files.allSatisfy(gone.deleted.contains) { return .init(path: path) }
            if isStopped() { return .init(path: path, error: "Stopped.") }
            let kept = files.filter { !complete.contains($0) }.count
            return .init(path: path, error: lost ?? (kept == 0 ? gone.error ?? Self.refused
                : "\(kept) file\(kept == 1 ? "" : "s") didn't match, or belong\(kept == 1 ? "s" : "") to a photo that wasn't copied completely, so nothing of it was deleted."))
        }
    }

    public func delete(_ paths: [String], emptyFolders: Set<String> = [], isStopped: @escaping PhoneFiles.Stop = { false }, progress: (Int) -> Void = { _ in }) -> [PhoneFiles.Outcome] {
        progress(0)
        // Only what was asked for: related files are added, and shown, before the question is asked.
        let files = Set(paths.flatMap(library.below))
        let gone = remove(files.sorted(), isStopped: isStopped) { n in progress(files.isEmpty ? 0 : n * paths.count / files.count) }
        return paths.map { p in
            let wanted = library.below(p)
            if wanted.isEmpty { return .init(path: p, error: "It is no longer on the iPhone.") }
            return .init(path: p, error: wanted.allSatisfy(gone.deleted.contains) ? nil : isStopped() ? "Stopped." : gone.error ?? Self.refused)
        }
    }

    private static let refused = "The iPhone didn't delete it."

    private func remove(_ paths: [String], isStopped: @escaping PhoneFiles.Stop, progress: (Int) -> Void = { _ in }) -> (deleted: Set<String>, error: String?) {
        var deleted = Set<String>(), start = 0
        while start < paths.count, !isStopped() {
            // Parts of a photo are next to each other, and never split between two requests.
            var end = min(start + 50, paths.count)
            while end < paths.count, library.family(of: paths[end - 1]).contains(paths[end]) { end += 1 }
            let batch = paths[start..<end]
            do {
                let ids = try device.delete(batch.map { library.files[$0]!.id }, isStopped: isStopped)
                deleted.formUnion(batch.filter { ids.contains(library.files[$0]!.id) })
            } catch { return (deleted, error.localizedDescription) }
            start = end
            progress(start)
        }
        return (deleted, nil)
    }

    /// Reads the original once more and compares every byte.
    private func matches(_ item: PhotoItem, _ copy: URL, isStopped: PhoneFiles.Stop) throws -> Bool {
        guard let h = try? FileHandle(forReadingFrom: copy) else { return false }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd(), Int64(size) == item.size, (try? h.seek(toOffset: 0)) != nil else { return false }
        var offset: Int64 = 0
        while offset < item.size {
            if isStopped() { return false }
            let isSame = try autoreleasepool { () throws -> Bool in
                let data = try device.read(item.id, offset: offset, length: min(4 << 20, item.size - offset))
                guard !data.isEmpty, let local = try? h.read(upToCount: data.count) else { return false }
                offset += Int64(data.count)
                return local == data
            }
            if !isSame { return false }
        }
        return offset == item.size
    }
}

extension CleanupAnalyzer {
    /// Suggestions for the photos and videos on an iPhone.
    public static func analyzeIPhone(index: ScanIndex, options o: Options, now: Date = Date()) -> [CleanupSuggestion] {
        var list = Collector(excluded: o.excluded)
        let cutoff = now.addingTimeInterval(-Double(o.downloadsDays) * 86_400)
        list.add("iphonerecordings", "Screen recordings", "Videos of the screen, which are often needed only once.",
                 "record.circle", .review, index.items.filter { $0.name.lowercased().hasPrefix("rpreplay") })
        list.add("iphonevideos", "Large videos", "Videos over 200 MB. Copy the ones you want to keep to your Mac first.",
                 "video", .review, index.items.filter { $0.category == .videos && $0.size >= 200_000_000 })
        // The camera never saves PNG files.
        list.add("iphonescreenshots", "Old screenshots", "PNG images older than \(o.downloadsDays) days. Most are screenshots, but images saved from apps can be among them.",
                 "camera.viewfinder", .review, index.items.filter { $0.ext == "png" && $0.modified < cutoff })
        return list.sorted
    }
}

#if DEBUG
/// A folder on the Mac that stands in for an iPhone in tests.
public final class FolderPhotos: PhotoDevice, @unchecked Sendable {
    private let folder: URL
    public init(_ folder: URL) { self.folder = folder }

    public func items(isStopped: @escaping PhoneFiles.Stop, progress: (Double) -> Void) throws -> [PhotoItem]? {
        var out: [PhotoItem] = []
        for case let p as String in FileManager.default.enumerator(atPath: folder.path) ?? .init() {
            let a = try FileManager.default.attributesOfItem(atPath: folder.path + "/" + p)
            guard a[.type] as? FileAttributeType == .typeRegular else { continue }
            out.append(PhotoItem(id: p, folders: Array(p.split(separator: "/").map(String.init).dropLast()), name: (p as NSString).lastPathComponent,
                                 size: a[.size] as! Int64, modified: a[.modificationDate] as! Date, created: a[.creationDate] as! Date))
        }
        return isStopped() ? nil : out
    }

    public func download(_ id: String, to folder: URL, name: String, isStopped: @escaping PhoneFiles.Stop) throws {
        try FileManager.default.copyItem(at: self.folder.appendingPathComponent(id), to: folder.appendingPathComponent(name))
    }

    public func read(_ id: String, offset: Int64, length: Int64) throws -> Data {
        let h = try FileHandle(forReadingFrom: folder.appendingPathComponent(id))
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(offset))
        return try h.read(upToCount: Int(length)) ?? Data()
    }

    public func delete(_ ids: [String], isStopped: @escaping PhoneFiles.Stop) throws -> Set<String> {
        Set(ids.filter { (try? FileManager.default.removeItem(at: folder.appendingPathComponent($0))) != nil })
    }
}
#endif
