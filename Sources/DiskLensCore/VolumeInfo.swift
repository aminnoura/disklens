import Foundation
import CoreServices

/// Capacity figures for one mounted volume, as macOS reports them.
public struct VolumeInfo: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let total: Int64
    /// Free space including purgeable space macOS can reclaim on demand.
    public let availableImportant: Int64
    /// Strictly free space right now.
    public let available: Int64
    public let format: String
    public let isInternal: Bool
    public let isRemovable: Bool
    public let isRoot: Bool
    public let isNetwork: Bool

    public var used: Int64 { max(0, total - max(availableImportant, available)) }
    public var purgeable: Int64 { max(0, availableImportant - available) }
    public var free: Int64 { available }

    public var symbol: String {
        if isNetwork { return "network" }
        if isRemovable || !isInternal { return "externaldrive" }
        return "internaldrive"
    }

    static let keys: [URLResourceKey] = [
        .volumeNameKey, .volumeLocalizedNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
        .volumeAvailableCapacityForImportantUsageKey, .volumeLocalizedFormatDescriptionKey,
        .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsRootFileSystemKey, .volumeIsLocalKey, .volumeURLKey,
    ]

    public init?(url: URL) {
        guard let v = try? url.resourceValues(forKeys: Set(Self.keys)) else { return nil }
        let volURL = v.volume ?? url
        name = v.volumeLocalizedName ?? v.volumeName ?? volURL.lastPathComponent
        path = volURL.path
        total = Int64(v.volumeTotalCapacity ?? 0)
        available = Int64(v.volumeAvailableCapacity ?? 0)
        availableImportant = v.volumeAvailableCapacityForImportantUsage ?? Int64(v.volumeAvailableCapacity ?? 0)
        format = v.volumeLocalizedFormatDescription ?? ""
        isInternal = v.volumeIsInternal ?? false
        isRemovable = v.volumeIsRemovable ?? false
        isRoot = v.volumeIsRootFileSystem ?? (path == "/")
        isNetwork = !(v.volumeIsLocal ?? true)
    }

    /// Storage that isn't mounted on the Mac, such as a phone's.
    init(name: String, path: String, total: Int64, available: Int64, format: String) {
        self.name = name; self.path = path; self.total = total; self.format = format
        self.available = available; availableImportant = available
        isInternal = false; isRemovable = true; isRoot = false; isNetwork = false
    }

    /// All user-visible mounted volumes, boot volume first.
    public static func all() -> [VolumeInfo] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var seen = Set<String>()
        var out: [VolumeInfo] = []
        for u in urls {
            guard let v = VolumeInfo(url: u), v.total > 0, seen.insert(v.path).inserted else { continue }
            out.append(v)
        }
        return out.sorted { ($0.isRoot ? 0 : 1, $0.name) < ($1.isRoot ? 0 : 1, $1.name) }
    }

    /// The volume that contains `path`.
    public static func containing(_ path: String) -> VolumeInfo? {
        VolumeInfo(url: URL(fileURLWithPath: path))
    }
}

/// Byte formatting in decimal (GB) or binary (GiB) units.
public enum ByteFormat {
    public static func string(_ bytes: Int64, binary: Bool) -> String {
        let base: Double = binary ? 1024 : 1000
        let units = binary ? ["B", "KiB", "MiB", "GiB", "TiB", "PiB"] : ["B", "KB", "MB", "GB", "TB", "PB"]
        var v = Double(bytes.magnitude)
        var i = 0
        while v >= base && i < units.count - 1 { v /= base; i += 1 }
        let sign = bytes < 0 ? "-" : ""
        if i == 0 { return "\(sign)\(Int(v)) B" }
        let digits = v >= 100 ? 1 : 2
        return sign + String(format: "%.\(digits)f", v) + " " + units[i]
    }

    /// "123,456,789 bytes"
    public static func exact(_ bytes: Int64) -> String {
        bytes.formatted(.number.grouping(.automatic)) + " bytes"
    }
}

/// Reads Spotlight's "last used" date, used for applications.
public enum SpotlightInfo {
    public static func lastUsed(path: String) -> Date? {
        guard let item = MDItemCreate(kCFAllocatorDefault, path as CFString) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }
}
