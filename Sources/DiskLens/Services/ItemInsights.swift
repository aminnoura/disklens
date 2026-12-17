import AppKit
import SwiftUI
import CoreServices
import DiskLensCore

/// A plain-language explanation of what a file or folder is.
struct ItemInsight: Sendable, Equatable {
    /// Replaces cryptic names (UUIDs, hashes) when known, e.g. "iPhone 15 · iOS 17.5".
    var title: String?
    var lines: [String] = []
    /// A short status like "Runtime removed" or "App not installed".
    var badge: String?
    var badgeIsWarning = false
}

/// Reads local metadata (plists, manifests, Spotlight) to explain items in cleanup lists.
enum ItemInsights {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: ItemInsight?] = [:]
    nonisolated(unsafe) private static var simctl: [String: [String: Any]]?

    static func cached(_ path: String) -> ItemInsight?? {
        lock.lock(); defer { lock.unlock() }
        return cache[path]
    }

    /// Call off the main thread; results are cached.
    static func describe(_ path: String) -> ItemInsight? {
        if let hit = cached(path) { return hit }
        let result = compute(path)
        lock.lock(); cache[path] = result; lock.unlock()
        return result
    }

    static func invalidate() {
        lock.lock(); cache = [:]; simctl = nil; lock.unlock()
    }

    private static let home = NSHomeDirectory()

    private static func compute(_ path: String) -> ItemInsight? {
        let name = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent
        let parentName = (parent as NSString).lastPathComponent
        let dev = "\(home)/Library/Developer"

        if parent == "\(dev)/CoreSimulator/Devices" { return simulator(path, udid: name) }
        if parent == "\(dev)/Xcode/DerivedData" { return derivedData(path, name: name) }
        if parent == "\(dev)/Xcode/Archives" { return archives(path) }
        if parentName.hasSuffix("DeviceSupport") { return deviceSupport(name, platform: parentName) }
        if parent == "\(home)/Library/Application Support/MobileSync/Backup" { return backup(path) }
        if path == "\(home)/.ollama/models" { return ollama(path) }
        if path == "\(home)/.cache/huggingface" || path == "\(home)/.cache/huggingface/hub" { return huggingFace(path) }
        if path.hasSuffix("/com.docker.docker/Data/vms") {
            return ItemInsight(title: "Docker Desktop virtual disk", lines: ["Holds all Docker images, containers, volumes and build cache."])
        }
        if ["node_modules", ".venv", "venv", "target", ".build", "Pods", ".gradle", "build", "dist", ".next", ".nuxt", "__pycache__", ".tox"].contains(name) {
            return buildFolder(path, name: name, project: parent)
        }
        if parent == "\(home)/Downloads" { return download(path) }
        if ["\(home)/Library/Caches", "\(home)/Library/Containers", "\(home)/Library/Group Containers",
            "\(home)/Library/Application Support", "\(home)/Library/Logs", "\(home)/Library/HTTPStorages",
            "\(home)/Library/Saved Application State", "\(home)/Library/WebKit"].contains(parent) {
            return appOwned(name)
        }
        return nil
    }

    // MARK: Simulators

    private static func simctlDevices() -> [String: [String: Any]] {
        lock.lock()
        if let s = simctl { lock.unlock(); return s }
        lock.unlock()
        var map: [String: [String: Any]] = [:]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["simctl", "list", "devices", "--json"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let devices = json["devices"] as? [String: [[String: Any]]] {
                for (runtime, list) in devices {
                    for var d in list {
                        d["runtime"] = runtime
                        if let udid = d["udid"] as? String { map[udid] = d }
                    }
                }
            }
        }
        lock.lock(); simctl = map; lock.unlock()
        return map
    }

    static func prettyRuntime(_ id: String) -> String {
        // com.apple.CoreSimulator.SimRuntime.iOS-17-5 -> iOS 17.5
        guard let last = id.split(separator: ".").last else { return id }
        let parts = last.split(separator: "-")
        guard let os = parts.first else { return String(last) }
        return "\(os) " + parts.dropFirst().joined(separator: ".")
    }

    static func prettyDeviceType(_ id: String) -> String {
        // com.apple.CoreSimulator.SimDeviceType.iPhone-15-Pro -> iPhone 15 Pro
        String(id.split(separator: ".").last ?? Substring(id)).replacingOccurrences(of: "-", with: " ")
    }

    private static func simulator(_ path: String, udid: String) -> ItemInsight? {
        let plist = NSDictionary(contentsOfFile: path + "/device.plist") as? [String: Any]
        let sim = simctlDevices()[udid]
        let deviceName = (sim?["name"] as? String) ?? (plist?["name"] as? String)
        let runtimeID = (sim?["runtime"] as? String) ?? (plist?["runtime"] as? String)
        let typeID = (sim?["deviceTypeIdentifier"] as? String) ?? (plist?["deviceType"] as? String)
        guard deviceName != nil || runtimeID != nil else { return nil }

        var insight = ItemInsight()
        insight.title = [deviceName, runtimeID.map(prettyRuntime)].compactMap { $0 }.joined(separator: " · ")
        var info: [String] = []
        if let typeID, let deviceName, prettyDeviceType(typeID) != deviceName { info.append("Model: \(prettyDeviceType(typeID))") }
        if let last = sim?["lastUsedAt"] as? String, let d = ISO8601DateFormatter().date(from: last) {
            info.append("Last used \(d.formatted(.relative(presentation: .named)))")
        } else {
            info.append("Never booted, or last used long ago")
        }
        insight.lines.append(info.joined(separator: " · "))

        let apps = installedSimulatorApps(path)
        if apps.isEmpty {
            insight.lines.append("No apps installed")
        } else {
            let shown = apps.prefix(6).joined(separator: ", ")
            insight.lines.append("Apps: \(shown)\(apps.count > 6 ? " and \(apps.count - 6) more" : "")")
        }
        if let available = sim?["isAvailable"] as? Bool, !available {
            insight.badge = "Runtime removed: Xcode can't use it"
            insight.badgeIsWarning = false
        } else if sim == nil && plist != nil {
            insight.badge = "Not registered with Xcode"
        }
        return insight
    }

    private static func installedSimulatorApps(_ devicePath: String) -> [String] {
        let base = devicePath + "/data/Containers/Bundle/Application"
        let fm = FileManager.default
        var names: [String] = []
        for container in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
            let dir = base + "/" + container
            for item in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where item.hasSuffix(".app") {
                let info = NSDictionary(contentsOfFile: dir + "/" + item + "/Info.plist") as? [String: Any]
                names.append((info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String) ?? String(item.dropLast(4)))
            }
        }
        return names.sorted()
    }

    // MARK: Xcode

    private static func derivedData(_ path: String, name: String) -> ItemInsight? {
        let info = NSDictionary(contentsOfFile: path + "/info.plist") as? [String: Any]
        let workspace = info?["WorkspacePath"] as? String
        let project = workspace.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
            ?? String(name.split(separator: "-").dropLast().joined(separator: "-"))
        var insight = ItemInsight(title: "Build data for “\(project)”")
        if let workspace {
            insight.lines.append(workspace.replacingOccurrences(of: home, with: "~"))
            if !FileManager.default.fileExists(atPath: workspace) {
                insight.badge = "Project no longer exists"
            }
        }
        insight.lines.append("Xcode rebuilds this the next time you build the project.")
        return insight
    }

    private static func archives(_ path: String) -> ItemInsight? {
        let fm = FileManager.default
        var apps: [String] = []
        for a in (try? fm.contentsOfDirectory(atPath: path)) ?? [] where a.hasSuffix(".xcarchive") {
            let info = NSDictionary(contentsOfFile: path + "/" + a + "/Info.plist") as? [String: Any]
            let props = info?["ApplicationProperties"] as? [String: Any]
            let appName = (info?["Name"] as? String) ?? String(a.dropLast(10))
            let version = props?["CFBundleShortVersionString"] as? String
            apps.append(version.map { "\(appName) \($0)" } ?? appName)
        }
        guard !apps.isEmpty else { return nil }
        return ItemInsight(title: "Archives: " + apps.prefix(4).joined(separator: ", ") + (apps.count > 4 ? " +\(apps.count - 4)" : ""),
                           lines: ["Needed only to symbolicate crash reports for these builds."])
    }

    /// Common Apple model identifiers.
    static let models: [String: String] = [
        "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max", "iPhone12,8": "iPhone SE (2nd gen)",
        "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max", "iPhone13,1": "iPhone 12 mini",
        "iPhone14,5": "iPhone 13", "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max", "iPhone14,4": "iPhone 13 mini",
        "iPhone14,6": "iPhone SE (3rd gen)", "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus", "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max", "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus", "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max", "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max", "iPhone17,5": "iPhone 16e",
    ]

    private static func deviceSupport(_ name: String, platform: String) -> ItemInsight? {
        // "iPhone14,2 17.5 (21F79)" or "17.5 (21F79)"
        let parts = name.split(separator: " ")
        var model: String?
        var rest = parts[...]
        if let first = parts.first, first.contains(",") {
            model = models[String(first)] ?? String(first)
            rest = parts.dropFirst()
        }
        let os = platform.replacingOccurrences(of: " DeviceSupport", with: "")
        let version = rest.joined(separator: " ")
        return ItemInsight(title: "Debug symbols for \(os) \(version)" + (model.map { " from \($0)" } ?? ""),
                           lines: ["Xcode copies these when you debug on a real device. They come back the next time you connect it."])
    }

    // MARK: Other sources

    private static func backup(_ path: String) -> ItemInsight? {
        guard let info = NSDictionary(contentsOfFile: path + "/Info.plist") as? [String: Any] else { return nil }
        let device = info["Device Name"] as? String ?? "Unknown device"
        let product = (info["Product Type"] as? String).map { models[$0] ?? $0 }
        let version = info["Product Version"] as? String
        var insight = ItemInsight(title: "Backup of “\(device)”")
        insight.lines.append([product, version.map { "iOS \($0)" }].compactMap { $0 }.joined(separator: " · "))
        if let d = info["Last Backup Date"] as? Date { insight.lines.append("Last backed up \(d.formatted(date: .abbreviated, time: .omitted))") }
        return insight
    }

    private static func ollama(_ path: String) -> ItemInsight? {
        let base = path + "/manifests/registry.ollama.ai"
        let fm = FileManager.default
        var models: [String] = []
        for ns in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
            for model in (try? fm.contentsOfDirectory(atPath: base + "/" + ns)) ?? [] {
                for tag in (try? fm.contentsOfDirectory(atPath: base + "/" + ns + "/" + model)) ?? [] where !tag.hasPrefix(".") {
                    models.append((ns == "library" ? "" : ns + "/") + model + ":" + tag)
                }
            }
        }
        guard !models.isEmpty else { return ItemInsight(title: "Ollama models") }
        return ItemInsight(title: "Ollama: \(models.count) model\(models.count == 1 ? "" : "s")",
                           lines: [models.sorted().prefix(8).joined(separator: ", ") + (models.count > 8 ? " …" : "")])
    }

    private static func huggingFace(_ path: String) -> ItemInsight? {
        let hub = path.hasSuffix("/hub") ? path : path + "/hub"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: hub)) ?? [])
            .filter { $0.hasPrefix("models--") || $0.hasPrefix("datasets--") }
            .map { $0.replacingOccurrences(of: "models--", with: "").replacingOccurrences(of: "datasets--", with: "dataset: ")
                .replacingOccurrences(of: "--", with: "/") }
            .sorted()
        guard !names.isEmpty else { return nil }
        return ItemInsight(title: "Hugging Face: \(names.count) model\(names.count == 1 ? "" : "s")",
                           lines: [names.prefix(6).joined(separator: ", ") + (names.count > 6 ? " …" : "")])
    }

    private static func buildFolder(_ path: String, name: String, project: String) -> ItemInsight? {
        let fm = FileManager.default
        let projectName = (project as NSString).lastPathComponent
        var kind: String
        switch name {
        case "node_modules": kind = "npm packages"
        case ".venv", "venv": kind = "Python virtual environment"
        case "__pycache__": kind = "Python bytecode cache"
        case "target": kind = fm.fileExists(atPath: project + "/Cargo.toml") ? "Rust build output" : "Maven build output"
        case ".build": kind = "Swift package build"
        case "Pods": kind = "CocoaPods dependencies"
        case ".gradle", "build": kind = "Gradle/JS build output"
        default: kind = "Build output"
        }
        var title = "\(kind) of “\(projectName)”"
        if name == "node_modules",
           let data = fm.contents(atPath: project + "/package.json"),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let pkg = json["name"] as? String, pkg != projectName {
            title += " (\(pkg))"
        }
        var insight = ItemInsight(title: title)
        // The project's own files (not this folder) tell when it was last worked on.
        let latest = ((try? fm.contentsOfDirectory(atPath: project)) ?? [])
            .filter { $0 != name && !$0.hasPrefix(".") }
            .compactMap { (try? fm.attributesOfItem(atPath: project + "/" + $0)[.modificationDate]) as? Date }
            .max()
        if let latest {
            insight.lines.append("Project last changed \(latest.formatted(.relative(presentation: .named)))")
            if latest < Date().addingTimeInterval(-180 * 86_400) { insight.badge = "Inactive project" }
        }
        insight.lines.append(project.replacingOccurrences(of: home, with: "~"))
        return insight
    }

    private static func download(_ path: String) -> ItemInsight? {
        guard let item = MDItemCreate(kCFAllocatorDefault, path as CFString),
              let sources = MDItemCopyAttribute(item, kMDItemWhereFroms) as? [String],
              let first = sources.first else { return nil }
        let host = URL(string: first)?.host ?? first
        return ItemInsight(lines: ["Downloaded from \(host)"])
    }

    /// Folders named after an app's bundle identifier.
    private static func appOwned(_ name: String) -> ItemInsight? {
        let id = name.hasSuffix(".savedState") ? String(name.dropLast(11)) : name
        // Group containers are prefixed with a team ID ("ABCDE12345.com.example.app").
        let candidates = [id, id.split(separator: ".", maxSplits: 1).count == 2 ? String(id.split(separator: ".", maxSplits: 1)[1]) : id]
        for c in candidates where c.contains(".") {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: c) {
                return ItemInsight(lines: ["Used by \(FileManager.default.displayName(atPath: url.path))"])
            }
        }
        if id.split(separator: ".").count >= 3, id.first?.isLetter == true, !id.hasPrefix("com.apple.") {
            return ItemInsight(lines: ["The app that made this isn't installed anymore"], badge: "Leftover from a removed app")
        }
        return nil
    }
}

/// Shows an item's insight below its name, loading it in the background.
struct InsightText: View {
    let path: String
    @State private var insight: ItemInsight?
    @State private var loaded = false

    var body: some View {
        Group {
            if let insight {
                VStack(alignment: .leading, spacing: 1) {
                    if let t = insight.title {
                        Text(t).font(.caption.weight(.medium))
                    }
                    ForEach(insight.lines, id: \.self) { l in
                        Text(l).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if let b = insight.badge {
                        Pill(text: b, color: insight.badgeIsWarning ? .red : .orange)
                    }
                }
            } else {
                // Keeps a view in the hierarchy so the loading task runs.
                Color.clear.frame(width: 1, height: 1)
            }
        }
        .task(id: path) {
            if let hit = ItemInsights.cached(path) { insight = hit; return }
            let p = path
            insight = await Task.detached(priority: .utility) { ItemInsights.describe(p) }.value
        }
    }
}
