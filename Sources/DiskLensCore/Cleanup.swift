import Foundation

public enum CleanupRisk: Int, Sendable, Comparable {
    case safe, review, careful
    public static func < (a: CleanupRisk, b: CleanupRisk) -> Bool { a.rawValue < b.rawValue }
    public var title: String {
        switch self {
        case .safe: "Safe to remove"
        case .review: "Review first"
        case .careful: "Be careful"
        }
    }
}

public struct CleanupSuggestion: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let symbol: String
    public let risk: CleanupRisk
    public let items: [FileNode]
    public let tip: String?
    public var total: Int64 { items.reduce(0) { $0 + $1.size } }
}

/// Known places where space can usually be reclaimed.
public enum CleanupAnalyzer {
    public struct Options: Sendable {
        public var home: String
        public var downloadsDays: Int
        public var excluded: [String]
        public init(home: String = NSHomeDirectory(), downloadsDays: Int = 90, excluded: [String] = []) {
            self.home = home; self.downloadsDays = downloadsDays; self.excluded = excluded
        }
    }

    /// Package-manager caches inside ~/Library/Caches get their own rule.
    static let toolCacheNames: Set<String> = ["Homebrew", "pip", "Yarn", "CocoaPods", "pnpm", "org.swift.swiftpm", "go-build", "ms-playwright", "node-gyp", "typescript", "JetBrains", "deno", "bun"]

    public static func isExcluded(_ path: String, _ excluded: [String]) -> Bool {
        excluded.contains { ex in
            let e = ex.hasSuffix("/") ? String(ex.dropLast()) : ex
            return !e.isEmpty && (path == e || path.hasPrefix(e + "/"))
        }
    }

    /// Items never overlap across suggestions: the first rule that claims a path wins.
    struct Collector {
        let excluded: [String]
        private var out: [CleanupSuggestion] = []
        private var claimed: [String] = []
        init(excluded: [String]) { self.excluded = excluded }

        var sorted: [CleanupSuggestion] { out.sorted { $0.total > $1.total } }

        private func overlaps(_ p: String) -> Bool {
            claimed.contains { c in p == c || p.hasPrefix(c + "/") || c.hasPrefix(p + "/") }
        }

        mutating func add(_ id: String, _ title: String, _ detail: String, _ symbol: String, _ risk: CleanupRisk, _ items: [FileNode], tip: String? = nil) {
            var kept: [FileNode] = []
            for n in items {
                let p = n.path
                guard !isExcluded(p, excluded), !overlaps(p) else { continue }
                kept.append(n)
                claimed.append(p)
            }
            kept.sort { $0.size > $1.size }
            guard !kept.isEmpty else { return }
            out.append(CleanupSuggestion(id: id, title: title, detail: detail, symbol: symbol, risk: risk, items: kept, tip: tip))
        }
    }

    public static func analyze(root: FileNode, index: ScanIndex, options o: Options) -> [CleanupSuggestion] {
        let h = o.home
        func node(_ p: String) -> FileNode? { root.descendant(atPath: p) }
        func kids(_ p: String, where pred: (FileNode) -> Bool = { _ in true }) -> [FileNode] {
            node(p)?.children.filter(pred) ?? []
        }
        func nodes(_ paths: [String]) -> [FileNode] { paths.compactMap(node) }
        var list = Collector(excluded: o.excluded)
        func add(_ id: String, _ title: String, _ detail: String, _ symbol: String, _ risk: CleanupRisk, _ items: [FileNode], tip: String? = nil) {
            list.add(id, title, detail, symbol, risk, items, tip: tip)
        }

        add("caches", "App caches", "Files apps keep to speed things up. Apps recreate them when needed.",
            "clock.arrow.circlepath", .safe,
            kids("\(h)/Library/Caches") { !toolCacheNames.contains($0.name) })

        let mlPaths = ["\(h)/.cache/huggingface", "\(h)/.cache/torch", "\(h)/.cache/whisper", "\(h)/.cache/lm-studio",
                       "\(h)/.ollama/models", "\(h)/.lmstudio/models", "\(h)/.cache/modelscope", "\(h)/.keras/models"]
        add("mlmodels", "Downloaded AI models", "Model weights cached by Hugging Face, Ollama, PyTorch, LM Studio and similar tools. They download again when needed, which can take a while.",
            "brain", .review,
            nodes(mlPaths),
            tip: "Model files are shared between versions, so prefer `huggingface-cli delete-cache` and `ollama rm <model>` to remove single models.")

        add("toolcaches", "Package manager caches",
            "Downloads cached by Homebrew, npm, pip, Yarn, Cargo, Gradle, Maven, Go and others.",
            "shippingbox", .safe,
            kids("\(h)/Library/Caches") { toolCacheNames.contains($0.name) }
            + nodes(["\(h)/.npm/_cacache", "\(h)/.gradle/caches", "\(h)/.m2/repository", "\(h)/.cargo/registry",
                     "\(h)/go/pkg/mod", "\(h)/Library/pnpm/store", "\(h)/.pnpm-store", "\(h)/.bun/install/cache",
                     "\(h)/.cocoapods/repos", "\(h)/Library/Caches/Yarn"])
            + kids("\(h)/.cache") { !mlPaths.contains($0.path) },
            tip: "You can also run `brew cleanup` and `npm cache clean --force`.")

        let dev = "\(h)/Library/Developer"
        add("xcode", "Xcode build data",
            "DerivedData, old archives and device support files. Xcode rebuilds what it needs.",
            "hammer", .safe,
            kids("\(dev)/Xcode/DerivedData") + kids("\(dev)/Xcode/iOS DeviceSupport")
            + kids("\(dev)/Xcode/watchOS DeviceSupport") + kids("\(dev)/Xcode/tvOS DeviceSupport")
            + kids("\(dev)/Xcode/visionOS DeviceSupport") + nodes(["\(dev)/CoreSimulator/Caches", "\(dev)/Xcode/Products"]))

        add("xcarchives", "Xcode archives", "App archives you exported. Keep the ones you may need to symbolicate crashes.",
            "archivebox", .review, kids("\(dev)/Xcode/Archives"))

        add("simulators", "iOS simulators", "Simulator devices and their data.",
            "iphone.gen3", .review, kids("\(dev)/CoreSimulator/Devices"),
            tip: "Prefer `xcrun simctl delete unavailable` to remove simulators for runtimes you no longer have.")

        // Project build folders under home (outside ~/Library).
        let lib = "\(h)/Library/"
        let fm = FileManager.default
        var buildDirs: [FileNode] = []
        for f in index.folders {
            let name = f.name
            let relevant: Bool
            switch name {
            case "node_modules", ".venv", "venv", "__pycache__", "Pods", ".next", ".nuxt", ".tox",
                 ".mypy_cache", ".pytest_cache", ".parcel-cache", ".turbo", ".angular":
                relevant = true
            case "target":
                relevant = fm.fileExists(atPath: f.parentPath + "/Cargo.toml") || fm.fileExists(atPath: f.parentPath + "/pom.xml")
            case ".gradle":
                relevant = fm.fileExists(atPath: f.parentPath + "/settings.gradle") || fm.fileExists(atPath: f.parentPath + "/build.gradle")
                    || fm.fileExists(atPath: f.parentPath + "/settings.gradle.kts") || fm.fileExists(atPath: f.parentPath + "/build.gradle.kts")
            case ".build":
                relevant = fm.fileExists(atPath: f.parentPath + "/Package.swift")
            case "build", "dist":
                relevant = fm.fileExists(atPath: f.parentPath + "/package.json") || fm.fileExists(atPath: f.parentPath + "/build.gradle")
            default:
                relevant = false
            }
            guard relevant else { continue }
            let p = f.path
            guard p.hasPrefix(h + "/"), !p.hasPrefix(lib), !p.hasPrefix("\(h)/.Trash") else { continue }
            // Skip tool homes like ~/.cache or ~/.npm (covered by the cache rules).
            let between = p.dropFirst(h.count + 1).split(separator: "/").dropLast()
            if between.contains(where: { $0.hasPrefix(".") }) { continue }
            // Only the outermost match (node_modules inside node_modules is covered by its parent).
            if f.lineage.dropLast().contains(where: { Categorizer.developerDirNames.contains($0.name) || $0.name == "target" || $0.name == "build" || $0.name == "dist" }) { continue }
            buildDirs.append(f)
        }
        add("buildfolders", "Project dependencies & build output",
            "node_modules, virtual environments, Rust/Swift/Gradle build folders. Reinstall or rebuild to get them back.",
            "folder.badge.gearshape", .review, buildDirs)

        add("docker", "Docker data", "Docker's virtual disk with images, containers and volumes.",
            "shippingbox.fill", .careful,
            nodes(["\(h)/Library/Containers/com.docker.docker/Data/vms", "\(h)/Library/Containers/com.docker.docker/Data/docker.raw"]),
            tip: "Prefer `docker system prune -a` to shrink this safely.")

        let cutoff = Date().addingTimeInterval(-Double(o.downloadsDays) * 86_400)
        add("downloads", "Old downloads", "Items in Downloads not modified or opened in \(o.downloadsDays) days.",
            "arrow.down.circle", .review, kids("\(h)/Downloads") { $0.lastActivity < cutoff })

        add("iosbackups", "iPhone & iPad backups", "Local device backups made by Finder.",
            "iphone", .review, kids("\(h)/Library/Application Support/MobileSync/Backup"))

        add("logs", "Logs & crash reports", "Diagnostic logs written by apps and the system.",
            "doc.text.magnifyingglass", .safe,
            kids("\(h)/Library/Logs") + kids("/Library/Logs") + kids("/private/var/log"))

        add("installers", "Installers & disk images", "Disk images and installer packages you may have already used.",
            "opticaldiscdrive", .review,
            index.items.filter {
                ["dmg", "pkg", "mpkg", "xip", "iso"].contains($0.ext) && $0.path.hasPrefix(h + "/") && !$0.path.hasPrefix(lib)
                    && $0.category != .trash && $0.enclosingPackage == nil
            })

        add("mail", "Mail downloads", "Attachments Mail saved when you opened them.",
            "paperclip", .safe, kids("\(h)/Library/Containers/com.apple.mail/Data/Library/Mail Downloads"))

        add("trash", "Trash", "Items already in the Trash.", "trash", .safe, kids("\(h)/.Trash"))

        return list.sorted
    }
}
