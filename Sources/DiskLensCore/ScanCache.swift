import Foundation

/// Saves and restores scan results in a compact binary file.
public enum ScanCache {
    static let magic: UInt32 = 0x444C_4E33 // "DLN3"

    struct Header: Codable {
        var rootPath: String
        var date: Date
        var duration: TimeInterval
        var threshold: Int64
        var stats: ScanStats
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
        let header = try JSONEncoder().encode(Header(rootPath: r.rootPath, date: r.date, duration: r.duration, threshold: r.threshold, stats: r.stats))
        w.put(UInt32(header.count))
        w.bytes.append(contentsOf: header)
        write(r.root, &w)
        return Data(w.bytes)
    }

    public static func save(_ r: ScanResult) throws {
        let data = try encode(r)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL(for: r.rootPath), options: .atomic)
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
            guard try r.get(UInt32.self) == magic else { throw CacheError.badFormat }
            let hlen = Int(try r.get(UInt32.self))
            let hdata = try r.slice(hlen)
            let header = try JSONDecoder().decode(Header.self, from: Data(hdata))
            let root = try read(&r)
            return ScanResult(rootPath: header.rootPath, root: root, stats: header.stats, date: header.date,
                              duration: header.duration, threshold: header.threshold, wasCancelled: false)
        }
    }

    private static func read(_ r: inout Reader) throws -> FileNode {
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
        let count = Int(try r.get(UInt32.self))
        n.children.reserveCapacity(count)
        for _ in 0..<count { n.attach(try read(&r)) }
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
