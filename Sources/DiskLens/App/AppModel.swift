import SwiftUI
import os
import DiskLensCore

enum SidebarItem: Hashable {
    case overview, explore, category(FileCategory)
    case largestFiles, largestFolders, oldLarge, duplicates, cleanup, emptyFolders
}

enum ExploreMode: String, CaseIterable, Identifiable {
    case sunburst = "Sunburst", treemap = "Treemap", list = "List"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .sunburst: "chart.pie"
        case .treemap: "square.grid.3x3.square"
        case .list: "list.bullet"
        }
    }
}

struct Toast: Identifiable, Equatable {
    let id = UUID()
    let text: String
    var canUndo = false
}

/// Thread-safe box for throttled progress callbacks.
final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1.0
    func shouldReport(_ p: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if p - last >= 0.005 || p >= 1 { last = p; return true }
        return false
    }
}

@Observable @MainActor
final class AppModel {
    // MARK: Settings (persisted)

    @ObservationIgnored private let ud = UserDefaults.standard
    private static let log = Logger(subsystem: "com.aminnoura.disklens", category: "scan")

    var binaryUnits: Bool { didSet { ud.set(binaryUnits, forKey: "binaryUnits") } }
    var logicalSizes: Bool { didSet { ud.set(logicalSizes, forKey: "logicalSizes") } }
    var thresholdKB: Int { didSet { ud.set(thresholdKB, forKey: "thresholdKB") } }
    var largeFileMB: Int { didSet { ud.set(largeFileMB, forKey: "largeFileMB") } }
    var oldDays: Int { didSet { ud.set(oldDays, forKey: "oldDays") } }
    var downloadsDays: Int { didSet { ud.set(downloadsDays, forKey: "downloadsDays"); refreshCleanup() } }
    var duplicateMinMB: Int { didSet { ud.set(duplicateMinMB, forKey: "duplicateMinMB") } }
    var maxRows: Int { didSet { ud.set(maxRows, forKey: "maxRows") } }
    var defaultRoot: String { didSet { ud.set(defaultRoot, forKey: "defaultRoot") } }
    var exclusionsText: String { didSet { ud.set(exclusionsText, forKey: "exclusions"); refreshCleanup() } }
    var appearance: Int { didSet { ud.set(appearance, forKey: "appearance"); applyAppearance() } }

    var excludedPaths: [String] {
        exclusionsText.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.map { ($0 as NSString).expandingTildeInPath }
    }

    // MARK: Scan state

    var volumes: [VolumeInfo] = []
    var scanRoot: String
    var volume: VolumeInfo?
    /// Other volumes in the same APFS container (Preboot, Recovery, VM…).
    var containerVolumes: [APFSVolumeUsage] = []
    var result: ScanResult?
    var index: ScanIndex?
    var fromCache = false
    var isScanning = false
    var progress = ScanProgress.Snapshot()
    var scanStarted = Date()
    var scanMeter = ScanMeter()
    /// Used bytes on the volume being scanned; nil when only a folder is scanned.
    var scanUsedBytes: Int64?
    var isStopping = false
    var isPartial: Bool { result?.root.isIncomplete ?? false }
    var hasFullDiskAccess = false
    var busyMessage: String?
    /// Bumped whenever the tree changes, so views recompute.
    var revision = 0

    @ObservationIgnored private var activeProgress: ScanProgress?
    @ObservationIgnored private var scanner: DiskScanner?

    // MARK: Navigation

    var sidebar: SidebarItem? = .overview
    var exploreNode: FileNode?
    var exploreSelection: FileNode?
    var backStack: [FileNode] = []
    var forwardStack: [FileNode] = []
    var exploreMode: ExploreMode = .sunburst
    var categoryFilters: [FileCategory: FileFilter] = [:]

    // MARK: Actions

    var trashRequest: TrashRequest?
    var notice: String?
    var toast: Toast?
    var quickLookURL: URL?
    @ObservationIgnored private var lastTrashed: [(original: URL, trashed: URL)] = []
    @ObservationIgnored var currentSelection: [FileNode] = []
    @ObservationIgnored var currentList: [FileNode] = []
    @ObservationIgnored var currentListName = "Files"

    // MARK: Analyses

    var cleanup: [CleanupSuggestion] = []
    var duplicates: [DuplicateGroup] = []
    var dupRunning = false
    var dupSearched = false
    var dupProgress = 0.0
    var dupStatus = ""
    @ObservationIgnored private var dupToken: ScanProgress?

    init() {
        let d = UserDefaults.standard
        d.register(defaults: [
            "binaryUnits": false, "logicalSizes": false, "thresholdKB": 512, "largeFileMB": 100,
            "oldDays": 365, "downloadsDays": 90, "duplicateMinMB": 1, "maxRows": 5000,
            "defaultRoot": "/", "exclusions": "", "appearance": 0,
        ])
        binaryUnits = d.bool(forKey: "binaryUnits")
        logicalSizes = d.bool(forKey: "logicalSizes")
        thresholdKB = d.integer(forKey: "thresholdKB")
        largeFileMB = d.integer(forKey: "largeFileMB")
        oldDays = d.integer(forKey: "oldDays")
        downloadsDays = d.integer(forKey: "downloadsDays")
        duplicateMinMB = d.integer(forKey: "duplicateMinMB")
        maxRows = d.integer(forKey: "maxRows")
        defaultRoot = d.string(forKey: "defaultRoot") ?? "/"
        exclusionsText = d.string(forKey: "exclusions") ?? ""
        appearance = d.integer(forKey: "appearance")
        scanRoot = d.string(forKey: "defaultRoot") ?? "/"
    }

    // MARK: Formatting

    func bytes(_ b: Int64) -> String { ByteFormat.string(b, binary: binaryUnits) }
    func size(_ n: FileNode) -> Int64 { n.size(logical: logicalSizes) }
    /// Sizes of folders that weren't fully scanned are lower bounds.
    func sizeText(_ n: FileNode) -> String { (n.isIncomplete ? "≥ " : "") + bytes(size(n)) }
    func bytes(_ a: Agg) -> Int64 { a.bytes(logical: logicalSizes) }
    var unitsLabel: String { binaryUnits ? "binary (1 GiB = 1,073,741,824 bytes)" : "decimal (1 GB = 1,000,000,000 bytes)" }

    func categoryTotal(_ c: FileCategory) -> Int64 { result.map { bytes($0.stats.category(c)) } ?? 0 }

    var scanRootName: String {
        if scanRoot == "/" { return volumes.first(where: \.isRoot)?.name ?? "Macintosh HD" }
        if scanRoot == NSHomeDirectory() { return "Home (\(NSUserName()))" }
        return (scanRoot as NSString).lastPathComponent
    }

    /// True when the scan covers a whole volume (so "unaccounted" means system/hidden data).
    var scanIsWholeVolume: Bool {
        guard let result, let volume else { return false }
        return result.rootPath == volume.path || (result.rootPath == "/" && volume.isRoot)
    }

    // MARK: Lifecycle

    func onLaunch() {
        refreshVolumes()
        hasFullDiskAccess = Permissions.hasFullDiskAccess()
        applyAppearance()
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--section"), i + 1 < args.count {
            switch args[i + 1] {
            case "explore": sidebar = .explore
            case "treemap": sidebar = .explore; exploreMode = .treemap
            case "list": sidebar = .explore; exploreMode = .list
            case "largest": sidebar = .largestFiles
            case "folders": sidebar = .largestFolders
            case "old": sidebar = .oldLarge
            case "cleanup": sidebar = .cleanup
            case "duplicates": sidebar = .duplicates
            case "empty": sidebar = .emptyFolders
            case let s where s.hasPrefix("category:"):
                if let c = FileCategory.allCases.first(where: { $0.title.lowercased().hasPrefix(s.dropFirst(9).lowercased()) }) { sidebar = .category(c) }
            default: break
            }
        }
        // `open DiskLens.app --args --scan ~/Movies` scans a folder right away.
        if let i = args.firstIndex(of: "--scan"), i + 1 < args.count {
            startScan(root: (args[i + 1] as NSString).expandingTildeInPath)
            return
        }
        let root = defaultRoot
        scanRoot = root
        volume = VolumeInfo.containing(root)
        Task {
            let loaded = await Task.detached(priority: .userInitiated) { () -> (ScanResult, ScanIndex)? in
                guard let r = ScanCache.load(root: root) else { return nil }
                return (r, ScanIndex(root: r.root))
            }.value
            if let (r, idx) = loaded, result == nil, !isScanning {
                adopt(r, index: idx, scanner: nil, fromCache: true)
            }
        }
    }

    func refreshVolumes() {
        volumes = VolumeInfo.all()
        volume = VolumeInfo.containing(scanRoot)
    }

    func applyAppearance() {
        switch appearance {
        case 1: NSApp?.appearance = NSAppearance(named: .aqua)
        case 2: NSApp?.appearance = NSAppearance(named: .darkAqua)
        default: NSApp?.appearance = nil
        }
    }

    // MARK: Scanning

    func startScan(root: String? = nil) {
        if let root { scanRoot = root }
        guard !isScanning else { return }
        hasFullDiskAccess = Permissions.hasFullDiskAccess()
        let p = ScanProgress()
        activeProgress = p
        progress = .init()
        scanMeter = ScanMeter()
        scanUsedBytes = nil
        isStopping = false
        isScanning = true
        scanStarted = Date()
        let s = DiskScanner(rootPath: scanRoot, threshold: Int64(thresholdKB) * 1024, progress: p)
        // Keep macOS from throttling (App Nap) while the window is in the background.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Scanning disk")
        Task {
            defer { ProcessInfo.processInfo.endActivity(activity) }
            startTicker(p)
            loadUsedBytes(for: s.rootPath)
            let (r, idx) = await Task.detached(priority: .userInitiated) { () -> (ScanResult, ScanIndex?) in
                let r = await s.scan()
                // Stopped before anything was read: nothing to show.
                if r.root.isIncomplete && r.root.children.isEmpty { return (r, nil) }
                return (r, ScanIndex(root: r.root))
            }.value
            isScanning = false
            isStopping = false
            let partial = r.root.isIncomplete
            // A complete scan of the same place is worth more than a partial one.
            let hasBetter = partial && result?.rootPath == r.rootPath && !isPartial
            guard let idx, !hasBetter else {
                if let result { scanRoot = result.rootPath }
                toast = Toast(text: result == nil ? "Scan stopped before anything was read." : "Scan stopped. Showing the previous results.")
                return
            }
            // A cancelled scanner can't rescan folders; a new one is made when needed.
            adopt(r, index: idx, scanner: r.wasCancelled ? nil : s, fromCache: false)
            if partial {
                toast = Toast(text: "Scan stopped. Showing the \(r.stats.fileCount.formatted()) files scanned so far.")
            } else {
                Task.detached(priority: .background) { try? ScanCache.save(r) }
            }
        }
    }

    /// Refreshes the numbers on screen. A plain timer, so nothing the scan does can hold it up.
    private func startTicker(_ p: ScanProgress) {
        var lastMeter = 0.0, lastLog = 0.0
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.isScanning, self.activeProgress === p else { timer.invalidate(); return }
                self.progress = p.snapshot()
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastMeter >= 1 {
                    lastMeter = now
                    self.scanMeter.update(items: self.progress.files + self.progress.dirs, at: now)
                }
                if now - lastLog >= 10 {
                    lastLog = now
                    let s = self.progress
                    Self.log.notice("scan: \(s.files) files, \(s.dirs) folders, \(s.bytes) bytes of \(self.scanUsedBytes ?? 0), \(Int(self.scanMeter.rate)) items/s")
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Progress can only be estimated when a whole volume is scanned.
    private func loadUsedBytes(for root: String) {
        let token = activeProgress
        DispatchQueue.global(qos: .userInitiated).async {
            guard let v = VolumeInfo.containing(root), root == v.path || (root == "/" && v.isRoot) else { return }
            let used = v.used
            DispatchQueue.main.async {
                guard self.isScanning, self.activeProgress === token else { return }
                self.scanUsedBytes = used
            }
        }
    }

    func cancelScan() {
        isStopping = true
        activeProgress?.cancel()
    }

    func chooseFolderAndScan() {
        if let path = FileActions.chooseFolder(message: "Choose a folder or disk to analyze") {
            startScan(root: path)
        }
    }

    private func adopt(_ r: ScanResult, index idx: ScanIndex, scanner s: DiskScanner?, fromCache cached: Bool) {
        result = r
        index = idx
        scanner = s
        fromCache = cached
        scanRoot = r.rootPath
        volume = VolumeInfo.containing(r.rootPath)
        exploreNode = r.root
        exploreSelection = nil
        backStack = []
        forwardStack = []
        duplicates = []
        dupSearched = false
        categoryFilters = [:]
        revision += 1
        refreshCleanup()
        fetchAppUsage()
        refreshContainer()
    }

    func refreshContainer() {
        let path = scanRoot
        containerVolumes = [] // may belong to the previously scanned disk
        Task {
            let volumes = await Task.detached(priority: .utility) { APFSInfo.containerVolumes(for: path) }.value
            if path == scanRoot { containerVolumes = volumes }
        }
    }

    func refreshCleanup() {
        guard let result, let index else { cleanup = []; return }
        let opts = CleanupAnalyzer.Options(downloadsDays: downloadsDays, excluded: excludedPaths)
        let root = result.root
        let rev = revision
        Task {
            let out = await Task.detached(priority: .utility) { CleanupAnalyzer.analyze(root: root, index: index, options: opts) }.value
            if rev == revision { cleanup = out }
        }
    }

    private func fetchAppUsage() {
        guard let apps = index?.byCategory[.apps] else { return }
        let targets = apps.filter { $0.isPackage && $0.ext == "app" }.prefix(3000)
        let paths = targets.map(\.path)
        Task {
            let dates = await Task.detached(priority: .utility) { paths.map { SpotlightInfo.lastUsed(path: $0) } }.value
            for (n, d) in zip(targets, dates) { if let d { n.lastUsed = d } }
            revision += 1
        }
    }

    private func rebuildDerived() {
        guard let result else { return }
        index = ScanIndex(root: result.root)
        let attached: (FileNode) -> Bool = { $0.root === result.root }
        backStack = backStack.filter(attached)
        forwardStack = forwardStack.filter(attached)
        if let e = exploreSelection, !attached(e) { exploreSelection = nil }
        duplicates = duplicates.compactMap { g in
            let files = g.files.filter(attached)
            return files.count > 1 ? DuplicateGroup(fileSize: g.fileSize, files: files) : nil
        }
        revision += 1
        volume = VolumeInfo.containing(result.rootPath)
        refreshCleanup()
    }

    private func saveCache() {
        // Never replace a complete saved scan with a partial one.
        guard let result, !result.root.isIncomplete, let data = try? ScanCache.encode(result) else { return }
        let url = ScanCache.fileURL(for: result.rootPath)
        Task.detached(priority: .background) {
            try? FileManager.default.createDirectory(at: ScanCache.directory, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Rescans one folder (after changes made outside the app or an undo).
    func rescan(_ node: FileNode) {
        Task { await rescanAsync(node) }
    }

    func rescanAsync(_ node: FileNode) async {
        guard let result else { return }
        var target = node.enclosingPackage ?? node
        if !target.isDirectory, let p = target.parent { target = p }
        if target.parent == nil { startScan(root: result.rootPath); return }
        let s = scanner ?? DiskScanner(rootPath: result.rootPath, threshold: result.threshold)
        scanner = s
        busyMessage = "Rescanning \(target.name)…"
        let path = target.path
        let fresh = await s.scanSubtree(path)
        busyMessage = nil
        guard target.root === result.root else { return }
        if let (newNode, stats) = fresh {
            let explored = exploreNode
            result.replace(target, with: newNode, stats: stats)
            if let e = explored, e === target || e.isDescendant(of: target) {
                exploreNode = result.root.descendant(atPath: e.path) ?? newNode
            }
        } else {
            if let e = exploreNode, e === target || e.isDescendant(of: target) { exploreNode = target.parent }
            result.remove(target)
        }
        rebuildDerived()
        saveCache()
    }

    // MARK: Explore navigation

    func explore(_ node: FileNode, select: FileNode? = nil) {
        var target = node
        if target.isItem && !target.isPackage, let p = target.parent { target = p }
        if let cur = exploreNode, cur !== target {
            backStack.append(cur)
            forwardStack = []
        }
        exploreNode = target
        exploreSelection = select ?? (node === target ? nil : node)
        sidebar = .explore
    }

    func goBack() {
        guard let prev = backStack.popLast() else { return }
        if let cur = exploreNode { forwardStack.append(cur) }
        exploreNode = prev
        exploreSelection = nil
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        if let cur = exploreNode { backStack.append(cur) }
        exploreNode = next
        exploreSelection = nil
    }

    func goUp() {
        guard let p = exploreNode?.parent else { return }
        explore(p)
    }

    func showCategory(_ c: FileCategory, filter: FileFilter? = nil) {
        if let filter { categoryFilters[c] = filter }
        sidebar = .category(c)
    }

    // MARK: Trash

    func requestTrash(_ nodes: [FileNode]) {
        requestTrash(items: nodes.map(TrashItem.init(node:)))
    }

    func requestTrash(items: [TrashItem]) {
        guard !items.isEmpty else { return }
        let blocked = items.filter { FileActions.isProtected($0.url.path) }
        let allowed = FileActions.outermost(items.filter { !FileActions.isProtected($0.url.path) })
        if !blocked.isEmpty {
            notice = "DiskLens won't remove these protected locations:\n" + blocked.prefix(6).map(\.url.path).joined(separator: "\n")
        }
        guard !allowed.isEmpty else { return }
        trashRequest = TrashRequest(items: allowed)
    }

    func performTrash(_ request: TrashRequest, permanently: Bool) {
        trashRequest = nil
        let items = request.items
        busyMessage = permanently ? "Deleting \(items.count) items…" : "Moving \(items.count) items to the Trash…"
        Task {
            let (done, failures) = await Task.detached(priority: .userInitiated) { () -> ([(TrashItem, URL?)], [String]) in
                var done: [(TrashItem, URL?)] = []
                var failures: [String] = []
                let fm = FileManager.default
                for item in items {
                    do {
                        if permanently {
                            try fm.removeItem(at: item.url)
                            done.append((item, nil))
                        } else {
                            var out: NSURL?
                            try fm.trashItem(at: item.url, resultingItemURL: &out)
                            done.append((item, out as URL?))
                        }
                    } catch {
                        failures.append("\(item.name): \(error.localizedDescription)")
                    }
                }
                return (done, failures)
            }.value
            busyMessage = nil
            applyRemoval(done.map(\.0))
            lastTrashed = permanently ? [] : done.compactMap { pair in pair.1.map { (pair.0.url, $0) } }
            let freed = done.reduce(Int64(0)) { $0 + $1.0.size }
            if !done.isEmpty {
                let verb = permanently ? "Deleted" : "Moved to Trash:"
                toast = Toast(text: "\(verb) \(done.count) item\(done.count == 1 ? "" : "s") · \(bytes(freed))",
                              canUndo: !lastTrashed.isEmpty)
            }
            if !failures.isEmpty {
                notice = "Some items couldn't be removed:\n" + failures.prefix(8).joined(separator: "\n")
                    + (hasFullDiskAccess ? "" : "\n\nGranting Full Disk Access may help.")
            }
        }
    }

    private func applyRemoval(_ items: [TrashItem]) {
        guard let result, !items.isEmpty else { return }
        for item in items {
            let path = item.url.path
            if let n = item.node ?? result.root.descendant(atPath: path), n.root === result.root, n.parent != nil {
                if let e = exploreNode, e === n || e.isDescendant(of: n) { exploreNode = n.parent }
                result.remove(n)
            } else {
                result.stats.emptyDirs.removeAll { $0 == path }
            }
        }
        rebuildDerived()
        saveCache()
    }

    func undoTrash() {
        let moves = lastTrashed
        guard !moves.isEmpty, let result else { return }
        lastTrashed = []
        toast = nil
        let fm = FileManager.default
        var restored: [String] = []
        for m in moves {
            try? fm.createDirectory(at: m.original.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.moveItem(at: m.trashed, to: m.original)) != nil { restored.append(m.original.path) }
        }
        let parents = Set(restored.map { ($0 as NSString).deletingLastPathComponent })
        Task {
            for p in parents {
                var path = p
                var node: FileNode?
                while node == nil && path.count >= result.rootPath.count {
                    if let n = result.root.descendant(atPath: path), n.isDirectory { node = n }
                    path = (path as NSString).deletingLastPathComponent
                }
                await rescanAsync(node ?? result.root)
            }
            toast = Toast(text: "Restored \(restored.count) item\(restored.count == 1 ? "" : "s") from the Trash")
        }
    }

    func emptyTrashRequest() {
        let trash = NSHomeDirectory() + "/.Trash"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: trash)) ?? []
        let items = names.filter { $0 != ".DS_Store" }.map { name -> TrashItem in
            let p = trash + "/" + name
            if let n = result?.root.descendant(atPath: p) { return TrashItem(node: n) }
            return TrashItem(path: p)
        }
        if items.isEmpty { toast = Toast(text: "The Trash is already empty"); return }
        trashRequest = TrashRequest(items: items, permanentOnly: true)
    }

    // MARK: Duplicates

    func findDuplicates() {
        guard let index, !dupRunning else { return }
        dupRunning = true
        dupProgress = 0
        dupStatus = "Comparing sizes…"
        let token = ScanProgress()
        dupToken = token
        let excluded = excludedPaths
        let items = index.items.filter { $0.category != .trash && !CleanupAnalyzer.isExcluded($0.path, excluded) }
        let minSize = Int64(max(1, duplicateMinMB)) * 1_000_000
        let box = ProgressBox()
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Finding duplicates")
        Task {
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let groups = await Task.detached(priority: .userInitiated) {
                DuplicateFinder.find(in: items, minSize: minSize, progress: { p, name in
                    guard box.shouldReport(p) else { return }
                    Task { @MainActor in self.dupProgress = p; self.dupStatus = name }
                }, isCancelled: { token.isCancelled })
            }.value
            duplicates = groups
            dupRunning = false
            dupSearched = true
        }
    }

    func cancelDuplicates() { dupToken?.cancel() }

    // MARK: Menu helpers

    func exportCurrentList() {
        guard !currentList.isEmpty else { toast = Toast(text: "Open a file list to export it"); return }
        FileActions.exportCSV(currentList, suggestedName: currentListName, binary: binaryUnits)
    }

    func quickLook(_ node: FileNode?) {
        quickLookURL = node?.url
    }
}
