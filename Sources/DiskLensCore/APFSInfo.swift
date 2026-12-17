import Foundation

/// Space used by each volume in an APFS container, from `diskutil apfs list -plist`.
public struct APFSVolumeUsage: Identifiable, Sendable, Hashable {
    public var id: String { device }
    public let device: String
    public let name: String
    public let roles: [String]
    public let consumed: Int64

    public var roleTitle: String { roles.first ?? "Volume" }
    /// The System and Data volumes are what a scan of "/" walks.
    public var isScannedThroughRoot: Bool { roles.contains("System") || roles.contains("Data") }
}

public enum APFSInfo {
    /// Volumes sharing the container that holds `path`.
    public static func containerVolumes(for path: String) -> [APFSVolumeUsage] {
        guard let info = plist(["info", "-plist", path]),
              let container = info["APFSContainerReference"] as? String,
              let list = plist(["apfs", "list", "-plist"]),
              let containers = list["Containers"] as? [[String: Any]],
              let c = containers.first(where: { ($0["ContainerReference"] as? String) == container }),
              let vols = c["Volumes"] as? [[String: Any]] else { return [] }
        return vols.compactMap { v in
            guard let dev = v["DeviceIdentifier"] as? String else { return nil }
            return APFSVolumeUsage(device: dev, name: v["Name"] as? String ?? dev,
                                   roles: v["Roles"] as? [String] ?? [],
                                   consumed: (v["CapacityInUse"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    static func plist(_ args: [String]) -> [String: Any]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}
