import Foundation

/// The open-source libimobiledevice tools, which are optional. They add app sizes and the iPhone's free space.
public struct IPhoneTools: Sendable {
    let folder: String

    /// Apps don't get the shell's PATH, so the usual places are checked.
    public static func find(environment: [String: String] = ProcessInfo.processInfo.environment) -> IPhoneTools? {
        let places = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        return places.first { p in
            ["idevice_id", "ideviceinfo", "ideviceinstaller"].allSatisfy { FileManager.default.isExecutableFile(atPath: p + "/" + $0) }
        }.map(IPhoneTools.init(folder:))
    }

    private func tool(_ name: String) -> ADB { ADB(url: URL(fileURLWithPath: folder + "/" + name)) }

    /// The connected device with this serial number, which may be written without the hyphen. Blocks.
    private func device(_ serial: String) throws -> String {
        let plain = { (s: String) in s.replacingOccurrences(of: "-", with: "").lowercased() }
        guard let list = tool("idevice_id").run(["-l"], timeout: 15),
              let id = list.split(whereSeparator: \.isWhitespace).map(String.init).first(where: { plain($0) == plain(serial) }) else {
            throw PhoneError.failed("The iPhone isn't reachable. Connect it with a cable, unlock it and tap Trust.")
        }
        return id
    }

    // MARK: Free space

    /// Blocks.
    public func capacity(of serial: String) -> (total: Int64, available: Int64)? {
        guard let id = try? device(serial),
              let text = tool("ideviceinfo").run(["-u", id, "-q", "com.apple.disk_usage", "-x"], timeout: 15) else { return nil }
        return Self.parseCapacity(Data(text.utf8))
    }

    static func parseCapacity(_ data: Data) -> (total: Int64, available: Int64)? {
        guard let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let total = (d["TotalDiskCapacity"] as? NSNumber)?.int64Value, total > 0,
              let free = ((d["TotalDataAvailable"] ?? d["AmountDataAvailable"]) as? NSNumber)?.int64Value, (0...total).contains(free) else { return nil }
        return (total, free)
    }

    // MARK: Apps

    /// All apps, largest first. Blocks.
    public func apps(of serial: String) throws -> [PhoneApp] {
        let attributes = ["CFBundleIdentifier", "CFBundleDisplayName", "CFBundleName", "ApplicationType", "StaticDiskUsage", "DynamicDiskUsage"]
        // Measuring the apps can take the iPhone a while.
        guard let text = tool("ideviceinstaller").run(["-u", try device(serial), "list", "--all", "--xml"] + attributes.flatMap { ["-a", $0] }, timeout: 120) else {
            throw PhoneError.failed("The iPhone didn't list its apps. Unlock it and try again.")
        }
        return try Self.parseApps(Data(text.utf8))
    }

    static func parseApps(_ data: Data) throws -> [PhoneApp] {
        guard let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] else {
            throw PhoneError.failed("The list of apps couldn't be read.")
        }
        return list.compactMap { a -> PhoneApp? in
            guard let id = a["CFBundleIdentifier"] as? String else { return nil }
            let name = [a["CFBundleDisplayName"], a["CFBundleName"]].compactMap { $0 as? String }.first { !$0.isEmpty }
            let app = (a["StaticDiskUsage"] as? NSNumber)?.int64Value, data = (a["DynamicDiskUsage"] as? NSNumber)?.int64Value
            return PhoneApp(id: id, name: name ?? id, appSize: max(0, app ?? 0), dataSize: max(0, data ?? 0), cacheSize: 0,
                            isSystem: a["ApplicationType"] as? String != "User", isDisabled: false, isMeasured: app != nil || data != nil)
        }
        .sorted { ($1.total, $0.id) < ($0.total, $1.id) }
    }

    static func isValid(id: String) -> Bool { id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) == id.startIndex..<id.endIndex }

    /// Uninstalls an app and everything it stored. Only apps from the App Store or a developer. Blocks.
    public func uninstall(_ id: String, serial: String) throws {
        guard Self.isValid(id: id) else { throw PhoneError.failed("This isn't a valid app.") }
        guard try apps(of: serial).contains(where: { $0.id == id && !$0.isSystem }) else {
            throw PhoneError.failed("It is no longer installed, or came with the iPhone.")
        }
        guard tool("ideviceinstaller").run(["-u", try device(serial), "uninstall", id], timeout: 120) != nil else {
            throw PhoneError.failed("The iPhone refused to uninstall this app.")
        }
        // The tool can report success too early, so the list decides.
        guard try !apps(of: serial).contains(where: { $0.id == id }) else { throw PhoneError.failed("The iPhone didn't uninstall this app.") }
    }
}
