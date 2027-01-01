import AppKit
import UniformTypeIdentifiers
import DiskLensCore

/// Something that can be moved to the Trash: a scanned node or a bare path.
struct TrashItem: Identifiable, Hashable {
    let path: String
    let url: URL
    let size: Int64
    let node: FileNode?
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    /// The folder wasn't fully scanned, so `size` is a lower bound.
    var isIncomplete: Bool { node?.isIncomplete ?? false }

    init(node: FileNode) { path = node.path; url = node.url; size = node.size; self.node = node }
    init(path: String, size: Int64 = 0) { self.path = path; url = URL(fileURLWithPath: path); self.size = size; node = nil }
}

struct TrashRequest: Identifiable {
    let id = UUID()
    let items: [TrashItem]
    /// For items already in the Trash: the only option is deleting them.
    var permanentOnly = false
    /// Set when the items are on a phone, which has no Trash.
    var phone: PhoneStorage?
    /// Files that weren't chosen, but belong to a photo that was.
    var addedParts = 0
    var total: Int64 { items.reduce(0) { $0 + $1.size } }
    var isIncomplete: Bool { items.contains(where: \.isIncomplete) }
}

enum FileActions {
    static let home = NSHomeDirectory()

    /// Paths DiskLens never deletes.
    static func isProtected(_ path: String) -> Bool {
        let p = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        let systemPrefixes = ["/System", "/usr", "/bin", "/sbin", "/private/var/db", "/Library/Apple", "/cores", "/dev", "/private/etc"]
        if systemPrefixes.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { return true }
        let exact: Set<String> = ["/", "/Applications", "/Library", "/Users", "/private", "/opt", "/Volumes", home,
                                  "\(home)/Library", "\(home)/Desktop", "\(home)/Documents", "\(home)/Downloads",
                                  "\(home)/Pictures", "\(home)/Movies", "\(home)/Music", "\(home)/Applications",
                                  "\(home)/Public", "\(home)/.Trash", "\(home)/Library/Caches",
                                  "\(home)/Library/Application Support", "\(home)/Library/Containers",
                                  "\(home)/Library/Group Containers", "\(home)/Library/Mobile Documents"]
        return exact.contains(p)
    }

    /// Drops items whose ancestor is also in the list.
    static func outermost(_ items: [TrashItem]) -> [TrashItem] {
        let paths = Set(items.map(\.path))
        return items.filter { item in
            var p = (item.path as NSString).deletingLastPathComponent
            while p.count > 1 {
                if paths.contains(p) { return false }
                p = (p as NSString).deletingLastPathComponent
            }
            return true
        }
    }

    static func reveal(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    static func open(_ url: URL) { NSWorkspace.shared.open(url) }

    static func applications(for url: URL) -> [URL] {
        Array(NSWorkspace.shared.urlsForApplications(toOpen: url).prefix(12))
    }

    static func open(_ url: URL, with app: URL) {
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    static func copyPaths(_ urls: [URL]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
    }

    static func csv(_ nodes: [FileNode], binary: Bool) -> String {
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let iso = ISO8601DateFormatter()
        func d(_ x: Date) -> String { x == .distantPast ? "" : iso.string(from: x) }
        var lines = ["Name,Path,Kind,Extension,Size (bytes),Size,Logical size (bytes),Modified,Created,Last accessed"]
        for n in nodes {
            lines.append([q(n.name), q(n.path), q(n.kindName), q(n.ext), "\(n.size)", q((n.isIncomplete ? "≥ " : "") + ByteFormat.string(n.size, binary: binary)),
                          "\(n.logicalSize)", d(n.modified), d(n.created), d(n.accessed)].joined(separator: ","))
        }
        return lines.joined(separator: "\n")
    }

    @MainActor
    static func exportCSV(_ nodes: [FileNode], suggestedName: String, binary: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = suggestedName + ".csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? csv(nodes, binary: binary).data(using: .utf8)?.write(to: url)
    }

    @MainActor
    static func chooseItems(message: String) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.message = message
        panel.prompt = "Copy"
        return panel.runModal() == .OK ? panel.urls : []
    }

    @MainActor
    static func chooseFolder(message: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = message
        panel.prompt = "Choose"
        guard panel.runModal() == .OK else { return nil }
        return panel.url?.path
    }
}

enum Permissions {
    /// Full Disk Access lets the app read Mail, Safari, other users' data, etc.
    static func hasFullDiskAccess() -> Bool {
        let probes = ["\(NSHomeDirectory())/Library/Application Support/com.apple.TCC/TCC.db",
                      "/Library/Application Support/com.apple.TCC/TCC.db",
                      "\(NSHomeDirectory())/Library/Safari/Bookmarks.plist"]
        for p in probes {
            let fd = open(p, O_RDONLY)
            if fd >= 0 { close(fd); return true }
        }
        return false
    }

    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
