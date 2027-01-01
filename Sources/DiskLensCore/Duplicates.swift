import Foundation
import CryptoKit

public struct DuplicateGroup: Identifiable, Sendable {
    public let id = UUID()
    public let fileSize: Int64
    public let files: [FileNode]
    public init(fileSize: Int64, files: [FileNode]) { self.fileSize = fileSize; self.files = files }
    /// Space that deleting all but one copy would free.
    public var wasted: Int64 { files.dropFirst().reduce(0) { $0 + $1.size } }
}

/// Finds identical files: same size, then same head/tail hash, then same full SHA-256.
public enum DuplicateFinder {
    public struct Candidate: Sendable { public let file: FileNode; public let path: String; let size: Int64 }

    /// Files that share their exact size with another one.
    public static func candidates(in items: [FileNode], minSize: Int64) -> [Candidate] {
        let files = items.filter { !$0.isDirectory && $0.logicalSize >= max(1, minSize) }
        return Dictionary(grouping: files, by: \.logicalSize).values.filter { $0.count > 1 }.joined()
            .map { Candidate(file: $0, path: $0.path, size: $0.logicalSize) }
    }

    public static func find(in items: [FileNode], minSize: Int64,
                            progress: @escaping (Double, String) -> Void,
                            isCancelled: @escaping () -> Bool) -> [DuplicateGroup] {
        find(candidates(in: items, minSize: minSize), progress: progress, isCancelled: isCancelled)
    }

    public static func find(_ candidates: [Candidate], progress: @escaping (Double, String) -> Void,
                            isCancelled: @escaping () -> Bool) -> [DuplicateGroup] {
        let bySize = Dictionary(grouping: candidates, by: \.size).filter { $0.value.count > 1 }
        let totalGroups = bySize.count
        var done = 0
        var groups: [DuplicateGroup] = []

        for (size, files) in bySize.sorted(by: { $0.key > $1.key }) {
            if isCancelled() { break }
            done += 1
            progress(Double(done) / Double(max(1, totalGroups)), files[0].file.name)
            // Pass 1: first and last 64 KB.
            var byQuick: [String: [Candidate]] = [:]
            for f in files {
                if let h = quickHash(f.path, size: size) { byQuick[h, default: []].append(f) }
            }
            for (_, same) in byQuick where same.count > 1 {
                if isCancelled() { break }
                // Pass 2: full content.
                var byFull: [String: [Candidate]] = [:]
                for f in same {
                    if size <= 128 * 1024 {
                        byFull["q", default: []].append(f) // the quick hash already covered the whole file
                    } else if let h = fullHash(f.path, size: size, isCancelled: isCancelled) {
                        byFull[h, default: []].append(f)
                    }
                }
                for (_, dupes) in byFull where dupes.count > 1 {
                    groups.append(DuplicateGroup(fileSize: size, files: dupes.map(\.file).sorted { $0.modified > $1.modified }))
                }
            }
        }
        progress(1, "")
        return groups.sorted { $0.wasted > $1.wasted }
    }

    /// The same for files on a phone, which compares their full contents itself. Blocks.
    public static func find(_ candidates: [Candidate], on phone: PhoneFiles, progress: (Double, String) -> Void,
                            isCancelled: @escaping @Sendable () -> Bool) throws -> [DuplicateGroup] {
        let files = candidates.sorted { ($0.size, $0.path) > ($1.size, $1.path) }
        // Large files take longer, so progress goes by bytes.
        var before: [Int64] = [0]
        for f in files { before.append(before.last! + f.size) }
        let total = Double(max(1, before.last!))
        let hashes = try phone.hashes(of: files.map(\.path), isStopped: isCancelled) { n in
            progress(Double(before[min(n, files.count)]) / total, files[min(n, files.count - 1)].file.name)
        }
        progress(1, "")
        return Dictionary(grouping: files.filter { hashes[Data($0.path.utf8)] != nil }) { "\($0.size) \(hashes[Data($0.path.utf8)]!)" }
            .values.filter { $0.count > 1 }
            .map { same in DuplicateGroup(fileSize: same[0].size, files: same.map(\.file).sorted { $0.modified > $1.modified }) }
            .sorted { $0.wasted > $1.wasted }
    }

    /// Hashes the first and last 64 KB. Returns nil unless every expected byte was read.
    static func quickHash(_ path: String, size: Int64) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        let chunk = 64 * 1024
        guard let head = try? h.read(upToCount: chunk), head.count == min(Int(size), chunk) else { return nil }
        hasher.update(data: head)
        if size > Int64(chunk * 2) {
            guard (try? h.seek(toOffset: UInt64(size) - UInt64(chunk))) != nil,
                  let tail = try? h.readToEnd(), tail.count == chunk else { return nil }
            hasher.update(data: tail)
        } else if size > Int64(chunk) {
            guard let rest = try? h.readToEnd(), rest.count == Int(size) - chunk else { return nil }
            hasher.update(data: rest)
        }
        return hex(hasher)
    }

    static func fullHash(_ path: String, size: Int64, isCancelled: () -> Bool) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        return fullHash(size: size, isCancelled: isCancelled) { try h.read(upToCount: 4 * 1024 * 1024) }
    }

    /// A failed read is not the end of the file: hashing only the part before it could make
    /// two different files look identical. Returns nil unless exactly `size` bytes were read.
    static func fullHash(size: Int64, isCancelled: () -> Bool, read: () throws -> Data?) -> String? {
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            if isCancelled() { return nil }
            let result = autoreleasepool { Result { try read() } }
            guard case .success(let chunk) = result else { return nil }
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
            total += Int64(data.count)
        }
        return total == size ? hex(hasher) : nil
    }

    private static func hex(_ hasher: SHA256) -> String {
        hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
