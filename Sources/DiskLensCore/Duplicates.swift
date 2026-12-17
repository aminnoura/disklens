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
    public static func find(in items: [FileNode], minSize: Int64,
                            progress: @escaping (Double, String) -> Void,
                            isCancelled: @escaping () -> Bool) -> [DuplicateGroup] {
        let candidates = items.filter { !$0.isDirectory && $0.logicalSize >= max(1, minSize) }
        let bySize = Dictionary(grouping: candidates, by: { $0.logicalSize }).filter { $0.value.count > 1 }
        let totalGroups = bySize.count
        var done = 0
        var groups: [DuplicateGroup] = []

        for (size, files) in bySize.sorted(by: { $0.key > $1.key }) {
            if isCancelled() { break }
            done += 1
            progress(Double(done) / Double(max(1, totalGroups)), files[0].name)
            // Pass 1: first and last 64 KB.
            var byQuick: [String: [FileNode]] = [:]
            for f in files {
                if let h = quickHash(f.path, size: size) { byQuick[h, default: []].append(f) }
            }
            for (_, same) in byQuick where same.count > 1 {
                if isCancelled() { break }
                // Pass 2: full content.
                var byFull: [String: [FileNode]] = [:]
                for f in same {
                    if size <= 128 * 1024 {
                        byFull["q", default: []].append(f) // the quick hash already covered the whole file
                    } else if let h = fullHash(f.path, isCancelled: isCancelled) {
                        byFull[h, default: []].append(f)
                    }
                }
                for (_, dupes) in byFull where dupes.count > 1 {
                    groups.append(DuplicateGroup(fileSize: size, files: dupes.sorted { $0.modified > $1.modified }))
                }
            }
        }
        progress(1, "")
        return groups.sorted { $0.wasted > $1.wasted }
    }

    static func quickHash(_ path: String, size: Int64) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        let chunk = 64 * 1024
        guard let head = try? h.read(upToCount: chunk) else { return nil }
        hasher.update(data: head)
        if size > Int64(chunk * 2) {
            try? h.seek(toOffset: UInt64(size) - UInt64(chunk))
            if let tail = try? h.read(upToCount: chunk) { hasher.update(data: tail) }
        } else if let rest = try? h.readToEnd() {
            hasher.update(data: rest)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fullHash(_ path: String, isCancelled: () -> Bool) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        while true {
            if isCancelled() { return nil }
            let data: Data? = autoreleasepool { try? h.read(upToCount: 4 * 1024 * 1024) }
            guard let data, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
