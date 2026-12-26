import Foundation

/// Space used by each volume in an APFS container, from `diskutil apfs list -plist`.
public struct APFSVolumeUsage: Identifiable, Sendable, Hashable {
    public var id: String { device }
    public let device: String
    public let name: String
    public let roles: [String]
    public let consumed: Int64
    /// The scan already covers this volume, so its files are counted under their categories.
    public let isScanned: Bool

    public var roleTitle: String { roles.first ?? "Volume" }
}

public enum APFSInfo {
    /// Volumes sharing the container that holds `path`, the root of a scanned volume.
    public static func containerVolumes(for path: String) -> [APFSVolumeUsage] {
        guard let info = plist(["info", "-plist", path]),
              let list = plist(["apfs", "list", "-plist"]) else { return [] }
        return volumes(info: info, list: list, isStartupDisk: path == "/")
    }

    static func volumes(info: [String: Any], list: [String: Any], isStartupDisk: Bool) -> [APFSVolumeUsage] {
        guard let container = info["APFSContainerReference"] as? String,
              let containers = list["Containers"] as? [[String: Any]],
              let c = containers.first(where: { ($0["ContainerReference"] as? String) == container }),
              let vols = c["Volumes"] as? [[String: Any]] else { return [] }
        let scannedDevice = info["DeviceIdentifier"] as? String
        return vols.compactMap { v in
            guard let dev = v["DeviceIdentifier"] as? String else { return nil }
            let roles = v["Roles"] as? [String] ?? []
            // A scan of "/" walks the System and Data volumes. Any other scan walks one volume.
            let isScanned = isStartupDisk ? roles.contains("System") || roles.contains("Data") : dev == scannedDevice
            return APFSVolumeUsage(device: dev, name: v["Name"] as? String ?? dev,
                                   roles: roles,
                                   consumed: (v["CapacityInUse"] as? NSNumber)?.int64Value ?? 0,
                                   isScanned: isScanned)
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
