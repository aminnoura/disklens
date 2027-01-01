import Foundation

/// One storage area of an Android phone: its shared storage or an SD card.
public struct PhoneStorage: Identifiable, Hashable, Sendable {
    public let serial: String
    /// The phone's name, with the SD card's label if it is one.
    public let name: String
    public let androidVersion: String
    /// Path on the phone.
    public let path: String
    public let total: Int64
    public let available: Int64

    public var isIPhone = false

    private static let scheme = "android@", iPhoneScheme = "iphone@"

    init(serial: String, name: String, androidVersion: String, path: String, total: Int64, available: Int64) {
        self.serial = serial; self.name = name; self.androidVersion = androidVersion; self.path = path; self.total = total; self.available = available
    }

    /// An iPhone's photos and videos. `total` is 0 if its capacity is unknown.
    public init(iPhone serial: String, name: String, total: Int64 = 0, available: Int64 = 0) {
        self.init(serial: serial, name: name, androidVersion: "", path: PhotoLibrary.rootPath, total: total, available: available)
        isIPhone = true
    }

    public var id: String { root }
    /// Identifies a scan of this storage. Never a valid path on the Mac, which always starts with "/".
    public var root: String { (isIPhone ? Self.iPhoneScheme : Self.scheme) + serial + path }
    public var isMain: Bool { path == "/sdcard" || isIPhone }

    public static func isPhone(root: String) -> Bool { root.hasPrefix(scheme) || isIPhone(root: root) }
    public static func isIPhone(root: String) -> Bool { root.hasPrefix(iPhoneScheme) }

    public var volume: VolumeInfo {
        VolumeInfo(name: name, path: root, total: total, available: available, format: isIPhone ? "iPhone" : "Android \(androidVersion)")
    }
}

/// A phone as listed by `adb devices`.
public struct PhoneConnection: Hashable, Sendable {
    public let serial: String
    /// "device" when ready, "unauthorized" until USB debugging is allowed on the phone.
    public let state: String
    public var isReady: Bool { state == "device" }
}

public enum PhoneError: LocalizedError, Equatable {
    case toolMissing, interrupted, failed(String)

    public var errorDescription: String? {
        switch self {
        case .toolMissing: "Android's adb tool wasn't found."
        case .interrupted: "The connection to the phone was lost before everything was read. Check the cable and that USB debugging is still on."
        case .failed(let message): message
        }
    }
}

/// Runs Google's `adb` tool. Everything that changes a phone is in `PhoneFiles`.
public struct ADB: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    /// Apps don't get the shell's PATH, so the usual places are checked.
    public static func find(home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment) -> ADB? {
        var places = ["ANDROID_HOME", "ANDROID_SDK_ROOT"].compactMap { environment[$0] }.map { $0 + "/platform-tools" }
        places += (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        places += ["\(home)/Library/Android/sdk/platform-tools", "/opt/homebrew/bin", "/usr/local/bin"]
        return places.map { $0 + "/adb" }.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { ADB(url: URL(fileURLWithPath: $0)) }
    }

    // MARK: Phones

    /// Nil when adb didn't answer. Blocks.
    public func connections() -> [PhoneConnection]? {
        run(["devices"], timeout: 15).map(Self.parseConnections)
    }

    static func parseConnections(_ text: String) -> [PhoneConnection] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "\t")
            return parts.count == 2 ? PhoneConnection(serial: String(parts[0]), state: String(parts[1])) : nil
        }
    }

    static let describeScript = """
    echo "name=$(settings get global device_name 2>/dev/null)"
    echo "model=$(getprop ro.product.model)"
    echo "android=$(getprop ro.build.version.release)"
    for d in /sdcard /storage/*-*; do [ -d "$d" ] && echo "df=$d|$(df -k "$d" | tail -n 1)"; done
    true
    """

    /// The storage areas of a connected phone. Blocks.
    public func storages(of serial: String) -> [PhoneStorage] {
        run(["-s", serial, "shell", "-n", "-T", Self.describeScript], timeout: 15).map { Self.parseStorages($0, serial: serial) } ?? []
    }

    static func parseStorages(_ text: String, serial: String) -> [PhoneStorage] {
        var values: [String: String] = [:]
        var disks: [(path: String, total: Int64, available: Int64)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]), value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard key == "df" else { values[key] = value; continue }
            let parts = value.split(separator: "|", maxSplits: 1)
            guard parts.count == 2 else { continue }
            // Filesystem, total, used, available, "70%", mount point
            let fields = parts[1].split(separator: " ")
            guard let percent = fields.firstIndex(where: { $0.hasSuffix("%") }), percent >= 3,
                  let total = Int64(fields[percent - 3]), let available = Int64(fields[percent - 1]) else { continue }
            disks.append((String(parts[0]), total * 1024, available * 1024))
        }
        let given = values["name"].flatMap { $0.isEmpty || $0 == "null" ? nil : $0 }
        let phone = given ?? values["model"].flatMap { $0.isEmpty ? nil : $0 } ?? "Android phone"
        return disks.map { d in
            PhoneStorage(serial: serial, name: d.path == "/sdcard" ? phone : "\(phone) – SD card \((d.path as NSString).lastPathComponent)",
                         androidVersion: values["android"] ?? "", path: d.path, total: d.total, available: d.available)
        }
    }

    // MARK: Running

    /// Quotes text for a shell, on the phone or the Mac, using only ASCII.
    static func quote(_ text: String) -> String {
        var out = "$'"
        for b in text.utf8 {
            switch b {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "/"), UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: " "):
                out.unicodeScalars.append(Unicode.Scalar(b))
            default: out += "\\" + String(repeating: "0", count: b < 8 ? 2 : b < 64 ? 1 : 0) + String(b, radix: 8)
            }
        }
        return out + "'"
    }

    /// Output of a short command, or nil if it failed or took too long.
    func run(_ arguments: [String], timeout: TimeInterval) -> String? {
        var out = Data()
        let deadline = Date().addingTimeInterval(timeout)
        let status = try? stream(arguments, shouldStop: { Date() > deadline }, onOutput: { out.append($0) }).status
        return status == 0 ? String(decoding: out, as: UTF8.self) : nil
    }

    /// Runs a command, handing over its output as it arrives. Blocks until it ends or `shouldStop` returns true.
    func stream(_ arguments: [String], shouldStop: @escaping @Sendable () -> Bool,
                onOutput: (Data) -> Void) throws -> (status: Int32, errors: String) {
        let p = Process()
        // `Process` rewrites accented letters in arguments, and phones can tell the two forms apart.
        // So the arguments travel as plain ASCII, and the shell turns them back into the exact bytes.
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "exec " + ([url.path] + arguments).map(Self.quote).joined(separator: " ")]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()

        // A stalled phone sends nothing, so stopping can't wait for the next output.
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { if shouldStop(), p.isRunning { p.terminate() } }
        timer.resume()
        defer { timer.cancel() }

        // Read separately, or a full error pipe would block adb. The adb server that the first
        // command starts keeps this pipe open, so its end is not waited for.
        let errors = ErrorText()
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; errors.finish() } else { errors.append(d) }
        }
        while true {
            let d = out.fileHandleForReading.availableData
            if d.isEmpty { break }
            onOutput(d)
        }
        p.waitUntilExit()
        let text = errors.text(waiting: 1)
        err.fileHandleForReading.readabilityHandler = nil
        return (p.terminationStatus, text)
    }

    private final class ErrorText: @unchecked Sendable {
        private let lock = NSLock()
        private let done = DispatchSemaphore(value: 0)
        private var data = Data()
        func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
        func finish() { done.signal() }
        func text(waiting seconds: TimeInterval) -> String {
            _ = done.wait(timeout: .now() + seconds)
            lock.lock(); defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }
}
