import DiskLensCore
import Foundation

/// Temporary copies of phone files for Quick Look and for opening in other apps.
/// They are removed when DiskLens quits.
@MainActor
enum PhonePreviews {
    private static let prefix = "DiskLens-previews-"
    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent(prefix + String(getpid()), isDirectory: true)
    /// Oldest first.
    private static var entries: [(key: String, url: URL, size: Int64)] = []
    private static let limit: Int64 = 5_000_000_000

    /// Changes when the file does, so an outdated copy is never shown.
    static func key(root: String, node: FileNode) -> String {
        "\(root)|\(node.path)|\(node.logicalSize)|\(node.modified.timeIntervalSince1970)"
    }

    static func existing(_ key: String) -> URL? {
        guard let i = entries.firstIndex(where: { $0.key == key }), FileManager.default.fileExists(atPath: entries[i].url.path) else { return nil }
        entries.append(entries.remove(at: i))
        return entries.last?.url
    }

    /// A new empty folder, after older copies made room for `size` more bytes.
    static func makeFolder(for size: Int64) throws -> URL {
        while !entries.isEmpty, entries.reduce(size, { $0 + $1.size }) > limit {
            try? FileManager.default.removeItem(at: entries.removeFirst().url.deletingLastPathComponent())
        }
        let url = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    static func add(_ key: String, url: URL, size: Int64) {
        // Locked, so no one edits a copy that is about to disappear.
        try? FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
        entries.append((key, url, size))
    }

    static func removeAll() {
        entries = []
        try? FileManager.default.removeItem(at: folder)
    }

    /// Copies left by a DiskLens that didn't quit normally.
    static func removeLeftovers() {
        let temp = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? [] where name.hasPrefix(prefix) {
            guard let pid = pid_t(name.dropFirst(prefix.count)), kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: temp.appendingPathComponent(name))
        }
    }
}
