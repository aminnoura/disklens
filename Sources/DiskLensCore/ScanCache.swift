import Foundation

/// Saves and restores scan results in a compact binary file.
public enum ScanCache {
    static let magic: UInt32 = 0x444C_4E34 // "DLN4"
    /// Version 1.0: no folder identities, folded entries, links or checkpoint.
    static let oldMagic: UInt32 = 0x444C_4E33 // "DLN3"

    struct Header: Codable {
        var rootPath: String
        var date: Date
        var duration: TimeInterval
        var threshold: Int64
        var stats: ScanStats
        var checkpoint: ChangeCheckpoint?
    }

    public static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("DiskLens", isDirectory: true)
    }

    public static func fileURL(for root: String) -> URL {
        let safe = root.replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent("scan\(safe.isEmpty ? "_" : safe).bin")
    }

    // MARK: Encoding

    public static func encode(_ r: ScanResult) throws -> Data {
        var w = Writer()
        w.put(magic)
        let header = try JSONEncoder().encode(Header(rootPath: r.rootPath, date: r.date, duration: r.duration, threshold: r.threshold, stats: r.stats, checkpoint: r.checkpoint))
        w.put(UInt32(header.count))
        w.bytes.append(contentsOf: header)
        write(r.root, &w)
        // Device numbers change when a disk is mounted again, so only the disk's role is saved.
        let main = device(of: r.rootPath)
        w.put(UInt32(r.links.count))
        for (key, path) in r.links {
            w.put(UInt8(key.dev == main ? 0 : 1))
            w.put(key.ino)
            w.put(path)
        }
        return Data(w.bytes)
    }

    public static func save(_ r: ScanResult) throws {
        let data = try encode(r)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL(for: r.rootPath), options: .atomic)
    }

    private static func device(of path: String) -> Int32 {
        var st = stat()
        return lstat(path, &st) == 0 ? st.st_dev : 0
    }

    private static func write(_ n: FileNode, _ w: inout Writer) {
        w.put(n.name)
        var flags: UInt8 = 0
        if n.isDirectory { flags |= 1 }
        if n.isPackage { flags |= 2 }
        if n.isHidden { flags |= 4 }
        w.put(flags)
        w.put(UInt8(n.category.rawValue))
        w.put(n.size); w.put(n.logicalSize); w.put(n.smallSize); w.put(n.smallLogicalSize)
        w.put(n.smallCount); w.put(n.fileCount); w.put(n.dirCount)
        w.put(n.modified.timeIntervalSince1970.bitPattern)
        w.put(n.created.timeIntervalSince1970.bitPattern)
        w.put(n.accessed.timeIntervalSince1970.bitPattern)
        if n.isDirectory {
            w.put(n.fileID)
            w.put(UInt32(n.folded.count))
            for e in n.folded {
                w.put(UInt8(e.category.rawValue)); w.put(e.age); w.put(UInt8(e.ext == nil ? 0 : 1)); w.put(e.ext ?? "")
                w.put(e.size); w.put(e.logical); w.put(e.count)
            }
        }
        w.put(UInt32(n.children.count))
        for c in n.children { write(c, &w) }
    }

    // MARK: Decoding

    public static func load(root: String) -> ScanResult? {
        guard let data = try? Data(contentsOf: fileURL(for: root), options: .mappedIfSafe) else { return nil }
        return try? decode(data)
    }

    public static func decode(_ data: Data) throws -> ScanResult {
        try data.withUnsafeBytes { raw -> ScanResult in
            var r = Reader(buf: raw)
            let version = try r.get(UInt32.self)
            guard version == magic || version == oldMagic else { throw CacheError.badFormat }
            let hlen = Int(try r.get(UInt32.self))
            let hdata = try r.slice(hlen)
            let header = try JSONDecoder().decode(Header.self, from: Data(hdata))
            let root = try read(&r, detailed: version == magic)
            let result = ScanResult(rootPath: header.rootPath, root: root, stats: header.stats, date: header.date,
                                    duration: header.duration, threshold: header.threshold, wasCancelled: false)
            guard version == magic else {
                result.isExact = false
                return result
            }
            result.checkpoint = header.checkpoint
            let main = device(of: header.rootPath), other = device(of: "/System/Volumes/Data")
            for _ in 0..<(try r.get(UInt32.self)) {
                let role = try r.get(UInt8.self), ino = try r.get(UInt64.self)
                result.links[InodeKey(dev: role == 0 ? main : other, ino: ino)] = try r.string()
            }
            return result
        }
    }

    private static func read(_ r: inout Reader, detailed: Bool) throws -> FileNode {
        let name = try r.string()
        let flags = try r.get(UInt8.self)
        let cat = FileCategory(rawValue: Int(try r.get(UInt8.self))) ?? .other
        let n = FileNode(name: name, isDirectory: flags & 1 != 0, isPackage: flags & 2 != 0, isHidden: flags & 4 != 0, category: cat)
        n.size = try r.get(Int64.self); n.logicalSize = try r.get(Int64.self)
        n.smallSize = try r.get(Int64.self); n.smallLogicalSize = try r.get(Int64.self)
        n.smallCount = try r.get(Int32.self); n.fileCount = try r.get(Int32.self); n.dirCount = try r.get(Int32.self)
        n.modified = Date(timeIntervalSince1970: Double(bitPattern: try r.get(UInt64.self)))
        n.created = Date(timeIntervalSince1970: Double(bitPattern: try r.get(UInt64.self)))
        n.accessed = Date(timeIntervalSince1970: Double(bitPattern: try r.get(UInt64.self)))
        if detailed && n.isDirectory {
            n.fileID = try r.get(UInt64.self)
            for _ in 0..<(try r.get(UInt32.self)) {
                let cat = FileCategory(rawValue: Int(try r.get(UInt8.self))) ?? .other
                let age = try r.get(UInt8.self), hasExt = try r.get(UInt8.self) == 1, ext = try r.string()
                n.folded.append(FoldedEntry(category: cat, age: min(age, 4), ext: hasExt ? ext : nil, size: try r.get(Int64.self),
                                            logical: try r.get(Int64.self), count: try r.get(Int32.self)))
            }
        }
        let count = Int(try r.get(UInt32.self))
        n.children.reserveCapacity(count)
        for _ in 0..<count { n.attach(try read(&r, detailed: detailed)) }
        return n
    }

    enum CacheError: Error { case badFormat, truncated }

    struct Writer {
        var bytes: [UInt8] = []
        mutating func put<T: FixedWidthInteger>(_ v: T) {
            withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) }
        }
        mutating func put(_ s: String) {
            let u = Array(s.utf8)
            put(UInt32(u.count))
            bytes.append(contentsOf: u)
        }
    }

    struct Reader {
        let buf: UnsafeRawBufferPointer
        var pos = 0
        mutating func get<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let n = MemoryLayout<T>.size
            guard pos + n <= buf.count else { throw CacheError.truncated }
            let v = buf.loadUnaligned(fromByteOffset: pos, as: T.self)
            pos += n
            return T(littleEndian: v)
        }
        mutating func slice(_ n: Int) throws -> UnsafeRawBufferPointer.SubSequence {
            guard pos + n <= buf.count else { throw CacheError.truncated }
            defer { pos += n }
            return buf[pos..<(pos + n)]
        }
        mutating func string() throws -> String {
            let n = Int(try get(UInt32.self))
            return String(decoding: try slice(n), as: UTF8.self)
        }
    }
}
