import SwiftUI
import os
import DiskLensCore

enum SidebarItem: Hashable {
    case overview, explore, category(FileCategory)
    case largestFiles, largestFolders, oldLarge, duplicates, cleanup, emptyFolders, phoneApps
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

/// A scan that is running, whether or not its results are on screen.
@MainActor
final class ScanJob {
    let root: String
    let progress: ScanProgress
    /// Results so far. Nil while an existing complete result stays in use.
    var result: ScanResult?
    /// Changes not yet passed on to the lists.
    var changes = TreeChanges()
    init(root: String, progress: ScanProgress) { self.root = root; self.progress = progress }
}

/// Whether the results on screen are being kept up to date.
enum FollowState { case off, catchingUp, live }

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
    var scanJob: ScanJob?
    var isScanning: Bool { scanJob != nil }
    /// The scan is adding to the results on screen.
    var isFillingIn: Bool { scanJob?.result.map { $0 === result } ?? false }
    private(set) var followState = FollowState.off
    /// The disk was disconnected since the last scan, so earlier changes are judged by its used space.
    private(set) var isReconnected = false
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

    @ObservationIgnored private var watcher: ChangeWatcher?
    @ObservationIgnored private var updater: DiskScanner?
    @ObservationIgnored private var pendingChanges = ChangeWatcher.Batch()
    @ObservationIgnored private var isProcessingChanges = false
    /// Folders that change all the time are read less often.
    @ObservationIgnored private var cooldown: [String: Date] = [:]
    /// Background work that is reading the tree. It must not change until this is zero.
    @ObservationIgnored private var treeReaders = 0
    /// Keeps removed nodes until views have dropped them from their selections.
    @ObservationIgnored private var retired: [FileNode] = []
    @ObservationIgnored private var listCost: TimeInterval = 0
    @ObservationIgnored private var cleanupCost: TimeInterval = 0
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var lastSave = Date.distantPast

    // MARK: Phones

    var phones: [PhoneStorage] { androidPhones + iPhones }
    var androidPhones: [PhoneStorage] = []
    var iPhones: [PhoneStorage] = []
    @ObservationIgnored let iPhoneWatcher = IPhoneWatcher()
    /// What the last scan of each connected iPhone found.
    @ObservationIgnored var photoLibraries: [String: PhotoLibrary] = [:]
    /// Only set in tests.
    @ObservationIgnored var standInIPhone: PhotoDevice?
    var phoneConnections: [PhoneConnection] = []
    var hasADB = false
    @ObservationIgnored var isLookingForPhones = false
    var phoneJob: PhoneJob?
    var phoneApps: [PhoneApp] = []
    var phoneAppsProblem: String?
    var uninstallRequest: UninstallRequest?
    var isLoadingPhoneApps = false
    /// The phone `phoneApps` is about.
    @ObservationIgnored var phoneAppsRoot = ""
    @ObservationIgnored var phoneChangedDuringScan: String?
    var namePrompt: NamePrompt?
    var nameText = ""

    // MARK: Navigation

    var sidebar: SidebarItem? = .overview
    var exploreNode: FileNode? { didSet { _ = exploreNode?.path } } // remembers the path in case the node goes away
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
        if isPhone { return phoneName(scanRoot) }
        return (scanRoot as NSString).lastPathComponent
    }

    /// True when the scan covers a whole volume (so "unaccounted" means system/hidden data).
    var scanIsWholeVolume: Bool {
        guard let result, let volume else { return false }
        return result.rootPath == volume.path || (result.rootPath == "/" && volume.isRoot)
    }

    // MARK: Lifecycle

    func onLaunch() {
        PhonePreviews.removeLeftovers()
        watchDisks()
        watchPhones()
        watchIPhones()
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
            case "apps": sidebar = .phoneApps
            case let s where s.hasPrefix("category:"):
                if let c = FileCategory.allCases.first(where: { $0.title.lowercased().hasPrefix(s.dropFirst(9).lowercased()) }) { sidebar = .category(c) }
            default: break
            }
        }
        // `open DiskLens.app --args --scan ~/Movies` scans a folder right away.
        if let i = args.firstIndex(of: "--scan"), i + 1 < args.count {
            open((args[i + 1] as NSString).expandingTildeInPath)
            return
        }
        let root = defaultRoot
        scanRoot = root
        volume = VolumeInfo.containing(root)
        // Only show what's there: a full scan should not start by itself.
        Task { _ = await showSaved(root) }
    }

    func refreshVolumes() {
        volumes = VolumeInfo.all()
        volume = volumeInfo(for: scanRoot)
    }

    func applyAppearance() {
        switch appearance {
        case 1: NSApp?.appearance = NSAppearance(named: .aqua)
        case 2: NSApp?.appearance = NSAppearance(named: .darkAqua)
        default: NSApp?.appearance = nil
        }
    }

    // MARK: Opening

    /// Shows a disk or folder, without scanning again if that can be avoided.
    func open(_ root: String) {
        if let job = scanJob, job.root == root {
            if let r = job.result, r !== result { show(r, following: false) }
            return
        }
        if let result, result.rootPath == root { checkForChanges(); return }
        if followState != .off, let node = result?.root.descendant(atPath: root), node.isDirectory {
            explore(node)
            toast = Toast(text: "Shown from the scan of \(scanRootName), which is up to date")
            return
        }
        let before = result
        Task {
            let shown = await showSaved(root)
            // Something else may have been opened in the meantime.
            if shown ? result?.rootPath == root && followState == .off : result === before { startScan(root: root) }
        }
    }

    /// Loads a saved scan and brings it up to date. False if there is none.
    private func showSaved(_ root: String) async -> Bool {
        let before = result
        busyMessage = "Opening \(name(of: root))…"
        let loaded = await Task.detached(priority: .userInitiated) { () -> (ScanResult, ScanIndex)? in
            guard let r = ScanCache.load(root: root) else { return nil }
            return (r, ScanIndex(root: r.root))
        }.value
        busyMessage = nil
        guard let (r, idx) = loaded, result === before else { return false }
        show(r, index: idx, fromCache: true)
        return true
    }

    /// The Scan button: a full scan only when changes can't be followed.
    func checkForChanges() {
        guard followState != .off else { startScan(); return }
        toast = Toast(text: followState == .live ? "\(scanRootName) is up to date. DiskLens follows changes as they happen."
                                                 : "Checking what changed since the last scan…")
    }

    // MARK: Scanning

    /// Reads everything again, in the background.
    func startScan(root: String? = nil) {
        let root = root ?? result?.rootPath ?? scanRoot
        guard scanJob == nil else {
            toast = Toast(text: "A scan of \(name(of: scanJob!.root)) is running. Stop it to start another one.")
            return
        }
        hasFullDiskAccess = Permissions.hasFullDiskAccess()
        let p = ScanProgress()
        progress = .init()
        scanMeter = ScanMeter()
        scanUsedBytes = nil
        isStopping = false
        scanStarted = Date()
        let job = ScanJob(root: root, progress: p)
        scanJob = job
        if result == nil { scanRoot = root }
        // Keep macOS from throttling (App Nap) while the window is in the background.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Scanning disk")
        startTicker(p)
        if PhoneStorage.isPhone(root: root) {
            Task {
                defer { ProcessInfo.processInfo.endActivity(activity) }
                await scanPhone(job)
            }
            return
        }
        loadUsedBytes(for: root)
        let scanner = DiskScanner(rootPath: root, threshold: Int64(thresholdKB) * 1024, progress: p)
        Task {
            defer { ProcessInfo.processInfo.endActivity(activity) }
            // Complete results stay on screen, and up to date, until the new ones are ready.
            if let result, result.rootPath == root, !isPartial { await scanBehind(job, scanner) } else { await scanInView(job, scanner) }
        }
    }

    private func scanBehind(_ job: ScanJob, _ scanner: DiskScanner) async {
        let (r, idx) = await Task.detached(priority: .userInitiated) { () -> (ScanResult, ScanIndex) in
            let r = await scanner.scan()
            return (r, ScanIndex(root: r.root))
        }.value
        scanJob = nil
        if r.root.isIncomplete { toast = Toast(text: "Scan stopped. The previous results are unchanged."); return }
        await finish(r, idx, isShown: result?.rootPath == r.rootPath)
    }

    private func scanInView(_ job: ScanJob, _ scanner: DiskScanner) async {
        var lastUpdate = Date()
        await scanner.scanInParts(begin: { r in
            job.result = r
            self.show(r, following: false)
        }, add: { parts in
            await self.waitForReaders()
            guard let r = job.result else { return }
            job.changes.merge(r.add(parts))
            guard self.result === r, Date().timeIntervalSince(lastUpdate) > max(1, 10 * self.listCost) else { return }
            self.treeChanged(job.changes)
            job.changes = TreeChanges()
            lastUpdate = Date()
        })
        guard let r = job.result else { scanJob = nil; return }
        await waitForReaders()
        r.finish(scannedBy: scanner)
        let idx = await readTree { ScanIndex(root: r.root) }
        scanJob = nil
        let isShown = result === r
        if r.root.isIncomplete {
            guard isShown else { return }
            index = idx
            settle()
            toast = Toast(text: "Scan stopped. Showing the \(r.stats.fileCount.formatted()) files scanned so far.")
            return
        }
        await finish(r, idx, isShown: isShown)
    }

    func finish(_ r: ScanResult, _ idx: ScanIndex, isShown: Bool) async {
        if isShown {
            show(r, index: idx, fromCache: false)
            await save(r)
        } else {
            await save(r)
            toast = Toast(text: "The scan of \(name(of: r.rootPath)) is finished. Choose it in the disk menu to see it.")
        }
    }

    func name(of root: String) -> String {
        if root == "/" { return volumes.first(where: \.isRoot)?.name ?? "Macintosh HD" }
        if root == NSHomeDirectory() { return "your home folder" }
        if PhoneStorage.isPhone(root: root) { return phoneName(root) }
        return (root as NSString).lastPathComponent
    }

    /// Refreshes the numbers on screen. A plain timer, so nothing the scan does can hold it up.
    private func startTicker(_ p: ScanProgress) {
        var lastMeter = 0.0, lastLog = 0.0
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.scanJob?.progress === p else { timer.invalidate(); return }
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
        let token = scanJob?.progress
        DispatchQueue.global(qos: .userInitiated).async {
            guard let v = VolumeInfo.containing(root), root == v.path || (root == "/" && v.isRoot) else { return }
            let used = v.used
            DispatchQueue.main.async {
                guard let token, self.scanJob?.progress === token else { return }
                self.scanUsedBytes = used
            }
        }
    }

    func cancelScan() {
        isStopping = true
        scanJob?.progress.cancel()
    }

    func chooseFolderAndScan() {
        if let path = FileActions.chooseFolder(message: "Choose a folder or disk to analyze") {
            open(path)
        }
    }

    /// Puts results on screen. Navigation is kept when they are for the same place.
    private func show(_ r: ScanResult, index idx: ScanIndex? = nil, fromCache cached: Bool = false, following: Bool = true) {
        let isSamePlace = result?.rootPath == r.rootPath
        if let old = result, old !== r, !isSamePlace, saveTask != nil { Task { await save(old) } }
        stopFollowing()
        if let result, result !== r { retired = [result.root] }
        result = r
        index = idx ?? ScanIndex(root: r.root)
        fromCache = cached
        scanRoot = r.rootPath
        if !isPhone, sidebar == .phoneApps { sidebar = .overview }
        if isIPhone, sidebar == .duplicates || sidebar == .emptyFolders { sidebar = .overview }
        volume = volumeInfo(for: r.rootPath)
        duplicates = []
        dupSearched = false
        if isSamePlace {
            settle()
        } else {
            exploreNode = r.root
            exploreSelection = nil
            backStack = []
            forwardStack = []
            categoryFilters = [:]
            cleanup = []
            revision += 1
        }
        refreshCleanup()
        fetchAppUsage()
        refreshContainer()
        if following { startFollowing(r) }
    }

    // MARK: Keeping up with changes

    /// Runs work that reads the tree in the background, and holds off changes to it meanwhile.
    func readTree<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        treeReaders += 1
        defer { treeReaders -= 1 }
        return await Task.detached(priority: .userInitiated, operation: work).value
    }

    /// Call right before changing the tree, without another `await` in between.
    private func waitForReaders() async {
        while treeReaders > 0 { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func startFollowing(_ r: ScanResult) {
        guard r.isExact, !r.root.isIncomplete, let c = r.checkpoint else { return }
        let coverage = c.coverage(for: r.rootPath)
        guard coverage != .none else { return }
        isReconnected = coverage == .sinceConnected
        updater = DiskScanner(updating: r)
        watcher = ChangeWatcher(root: r.rootPath, since: c.eventID) { [weak self] batch in
            Task { @MainActor in self?.receive(batch, for: r) }
        }
        followState = watcher == nil ? .off : .catchingUp
    }

    private func stopFollowing() {
        watcher?.stop()
        watcher = nil
        updater = nil
        pendingChanges = .init()
        cooldown = [:]
        followState = .off
        isReconnected = false
    }

    private func receive(_ batch: ChangeWatcher.Batch, for r: ScanResult) {
        guard result === r, watcher != nil else { return }
        pendingChanges.merge(batch)
        guard !isProcessingChanges else { return }
        isProcessingChanges = true
        Task {
            await processChanges(r)
            isProcessingChanges = false
            // Changes for newly opened results may have arrived in the meantime.
            if let now = result, now !== r { receive(.init(), for: now) }
        }
    }

    private func processChanges(_ r: ScanResult) async {
        while result === r, watcher != nil {
            let batch = pendingChanges
            let isIdle = batch.folders.isEmpty && batch.trees.isEmpty && !batch.isCaughtUp && !batch.isLost
            if isIdle { return }
            // Past this point a full scan is faster than reading single folders.
            if batch.isLost || batch.folders.count > max(5000, r.stats.dirCount / 2) {
                Self.log.notice("can't follow changes: lost=\(batch.isLost), folders=\(batch.folders.count)")
                stopFollowing()
                fromCache = true
                // The disk may just have been ejected.
                if FileManager.default.fileExists(atPath: r.rootPath) { startScan(root: r.rootPath) }
                return
            }
            let started = Date()
            pendingChanges = .init()
            var requests = await readTree { () -> [ScanResult.RefreshRequest] in
                r.folders(holding: batch.folders).map(r.refreshRequest(for:))
            }
            // Folders that take long to read and were read a moment ago can wait.
            var waiting: [ScanResult.RefreshRequest] = []
            if followState == .live {
                waiting = requests.filter { (cooldown[$0.path] ?? .distantPast) > started }
                requests.removeAll { (cooldown[$0.path] ?? .distantPast) > started }
            }
            guard result === r, let updater else { return }
            let updates = await updater.refresh(requests)
            await waitForReaders()
            guard result === r else { return }
            let changes = r.apply(updates)
            for t in batch.trees { if let n = r.root.nearestFolder(to: t) { await rescanAsync(n) } }
            guard result === r, watcher != nil else { return }
            pendingChanges.folders.formUnion(waiting.map(\.path))
            if cooldown.count > 1000 { cooldown = cooldown.filter { $0.value > started } }
            for u in updates where u.seconds > 0.02 { cooldown[u.path] = Date().addingTimeInterval(min(300, 100 * u.seconds)) }
            await waitForReaders()
            if waiting.isEmpty, batch.lastEventID > 0 { r.checkpoint?.eventID = batch.lastEventID }
            if !changes.isEmpty {
                treeChanged(changes)
                // Saving a scan changes a folder too, which is no reason to save again.
                if !requests.allSatisfy({ $0.path.hasPrefix(ScanCache.directory.path) }) { saveSoon() }
            }
            if batch.isCaughtUp {
                Self.log.notice("caught up: \(requests.count) folders read in \(Date().timeIntervalSince(started), format: .fixed(precision: 1)) s")
                if isReconnected {
                    if hasMissedChanges(r) { stopFollowing(); startScan(root: r.rootPath); return }
                    r.adoptCurrentLog()
                }
                followState = .live
                fromCache = false
            }
            guard followState == .live else { continue }
            await pause(max(1, 10 * listCost))
        }
    }

    /// Waits between updates. While no window is visible, that's until one is or a minute has passed.
    private func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .seconds(seconds))
        let start = Date()
        while !NSApp.isActive, !NSApp.occlusionState.contains(.visible), Date().timeIntervalSince(start) < 60 { try? await Task.sleep(for: .seconds(1)) }
    }

    /// Whether the used space shows changes that weren't logged, for example because another computer made them.
    private func hasMissedChanges(_ r: ScanResult) -> Bool {
        guard let before = r.checkpoint?.unexplained, let now = r.unexplainedSpace() else { return true }
        Self.log.notice("reconnected disk: \(now - before) bytes differ")
        return abs(now - before) > 50_000_000
    }

    private func watchDisks() {
        let center = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ body: @escaping @MainActor (AppModel, String) -> Void) {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let path = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path else { return }
                MainActor.assumeIsolated { if let self { body(self, path) } }
            }
        }
        on(NSWorkspace.willUnmountNotification) { model, path in
            // Reconnecting can only be compared with a state saved now.
            guard let r = model.result, r.rootPath == path, model.followState == .live, model.treeReaders == 0 else { return }
            r.checkpoint?.unexplained = r.unexplainedSpace()
            model.stopFollowing()
            model.fromCache = true
            Task { await model.write(r) }
        }
        on(NSWorkspace.didUnmountNotification) { model, _ in model.refreshVolumes() }
        on(NSWorkspace.didMountNotification) { model, path in
            model.refreshVolumes()
            if let r = model.result, r.rootPath == path, model.followState == .off, !model.isScanning { model.startFollowing(r) }
        }
    }

    func isInTree(_ n: FileNode) -> Bool { result.map { n.root === $0.root } ?? false }

    /// Updates everything made from the tree after part of it changed.
    private func treeChanged(_ changes: TreeChanges) {
        guard let result, let old = index, !changes.isEmpty else { return }
        let start = Date()
        retired = changes.removed
        index = old.applying(changes, root: result.root)
        settle()
        listCost = Date().timeIntervalSince(start)
    }

    /// Moves navigation and lists off nodes that are no longer in the tree.
    private func settle() {
        guard let result else { return }
        let attached: (FileNode) -> Bool = { $0.root === result.root }
        func current(_ n: FileNode) -> FileNode? { attached(n) ? n : result.root.descendant(atPath: n.path) }
        if let e = exploreNode, !attached(e) { exploreNode = result.root.nearestFolder(to: e.path) ?? result.root }
        if let e = exploreSelection { exploreSelection = current(e) }
        backStack = backStack.compactMap(current)
        forwardStack = forwardStack.compactMap(current)
        duplicates = duplicates.compactMap { g in
            let files = g.files.filter(attached)
            if files.count == g.files.count { return g }
            return files.count > 1 ? DuplicateGroup(fileSize: g.fileSize, files: files) : nil
        }
        revision += 1
        volume = volumeInfo(for: result.rootPath)
        refreshCleanup()
    }

    // MARK: Saving

    /// Saves now and then. Changes that aren't saved yet are found again on the next launch.
    private func saveSoon() {
        guard saveTask == nil, let r = result, !r.root.isIncomplete else { return }
        let wait = max(20, 300 - Date().timeIntervalSince(lastSave))
        saveTask = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            saveTask = nil
            if result === r { await save(r) }
        }
    }

    private func save(_ r: ScanResult) async {
        saveTask?.cancel()
        saveTask = nil
        // Never replace a complete saved scan with a partial one.
        guard !r.root.isIncomplete else { return }
        await waitForReaders()
        r.checkpoint?.unexplained = r.unexplainedSpace()
        await write(r)
    }

    private func write(_ r: ScanResult) async {
        lastSave = Date()
        let data = await readTree { try? ScanCache.encode(r) }
        guard let data else { return }
        let url = ScanCache.fileURL(for: r.rootPath)
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: ScanCache.directory, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }.value
    }

    func refreshContainer() {
        let path = scanRoot
        containerVolumes = [] // may belong to the previously scanned disk
        guard !isPhone else { return }
        Task {
            let volumes = await Task.detached(priority: .utility) { APFSInfo.containerVolumes(for: path) }.value
            if path == scanRoot { containerVolumes = volumes }
        }
    }

    func refreshCleanup() {
        guard result != nil else { cleanup = []; return }
        guard cleanupTask == nil else { return } // one is about to run
        cleanupTask = Task {
            // Changes often come in bursts.
            if !cleanup.isEmpty { try? await Task.sleep(for: .seconds(max(1, 20 * cleanupCost))) }
            cleanupTask = nil
            guard let result, let index else { return }
            let opts = CleanupAnalyzer.Options(downloadsDays: downloadsDays, excluded: excludedPaths)
            let start = Date()
            let isPhone = isPhone, isIPhone = isIPhone
            let out = await readTree {
                isIPhone ? CleanupAnalyzer.analyzeIPhone(index: index, options: opts)
                    : isPhone ? CleanupAnalyzer.analyzePhone(root: result.root, index: index, options: opts)
                    : CleanupAnalyzer.analyze(root: result.root, index: index, options: opts)
            }
            cleanupCost = Date().timeIntervalSince(start)
            if self.result === result { cleanup = out }
        }
    }

    /// Whether the cleanup page lists this item as "Safe to remove".
    func isSafeToClean(_ path: String) -> Bool {
        cleanup.contains { s in s.risk == .safe && s.items.contains { $0.path == path } }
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

    /// Rescans one folder (after changes made outside the app or an undo).
    func rescan(_ node: FileNode) {
        Task { await rescanAsync(node) }
    }

    func rescanAsync(_ node: FileNode) async {
        guard let result else { return }
        // A phone lists everything in one go.
        if isPhone { startScan(root: result.rootPath); return }
        var target = node.enclosingPackage ?? node
        if !target.isDirectory, let p = target.parent { target = p }
        if target.parent == nil { startScan(root: result.rootPath); return }
        let s = updater ?? DiskScanner(updating: result)
        busyMessage = "Rescanning \(target.name)…"
        let fresh = await s.scanSubtree(target.path)
        busyMessage = nil
        await waitForReaders()
        guard self.result === result, target.root === result.root else { return }
        var changes = TreeChanges()
        changes.removed = [target]
        changes.resized = Set(target.lineage.dropLast())
        if let (newNode, stats) = fresh {
            result.replace(target, with: newNode, stats: stats)
            changes.added = [newNode]
        } else {
            result.remove(target)
        }
        treeChanged(changes)
        saveSoon()
    }

    /// Reads the given folders again, without their subfolders.
    private func refresh(folders paths: Set<String>) async {
        guard let result, !isPhone else { return }
        guard result.isExact else {
            for n in result.folders(holding: paths) { await rescanAsync(n) }
            return
        }
        let scanner = updater ?? DiskScanner(updating: result)
        let updates = await scanner.refresh(result.folders(holding: paths).map(result.refreshRequest(for:)))
        await waitForReaders()
        guard self.result === result else { return }
        treeChanged(result.apply(updates))
        saveSoon()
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
        // Items that have left the tree have no reliable path any more.
        requestTrash(items: nodes.filter(isInTree).map(TrashItem.init(node:)))
    }

    func requestTrash(items: [TrashItem]) {
        guard !items.isEmpty else { return }
        if isPhone { requestPhoneDelete(items); return }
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
        // A phone's paths mean nothing on the Mac.
        if request.phone != nil { deleteFromPhone(request); return }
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
            await applyRemoval(done.map(\.0))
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

    func applyRemoval(_ items: [TrashItem]) async {
        await waitForReaders()
        guard let result, !items.isEmpty else { return }
        var changes = TreeChanges()
        for item in items {
            let path = item.path
            // Following changes may have removed the item already.
            let node = item.node.flatMap { $0.root === result.root ? $0 : nil } ?? result.root.descendant(atPath: path)
            if let n = node, n.parent != nil {
                changes.removed.append(n)
                changes.resized.formUnion(n.lineage.dropLast())
                result.remove(n)
            } else {
                result.stats.emptyDirs.removeAll { $0 == path }
                changes.resized.insert(result.root)
            }
        }
        treeChanged(changes)
        saveSoon()
    }

    func undoTrash() {
        let moves = lastTrashed
        guard !moves.isEmpty else { return }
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
            await refresh(folders: parents)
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
        guard let index, !dupRunning, !isIPhone else { return }
        let phone = phone(for: scanRoot)
        if isPhone, phone == nil {
            notice = "\(phoneName(scanRoot)) isn't connected. Connect it with a cable and unlock it."
            return
        }
        dupRunning = true
        dupProgress = 0
        dupStatus = "Comparing sizes…"
        let token = ScanProgress()
        dupToken = token
        let excluded = excludedPaths
        // Taken now, because the tree may change during the search.
        let candidates = DuplicateFinder.candidates(in: index.items, minSize: Int64(max(1, duplicateMinMB)) * 1_000_000)
            .filter { $0.file.category != .trash && !CleanupAnalyzer.isExcluded($0.path, excluded) }
        let box = ProgressBox()
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Finding duplicates")
        Task {
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let report: @Sendable (Double, String) -> Void = { p, name in
                guard box.shouldReport(p) else { return }
                Task { @MainActor in self.dupProgress = p; self.dupStatus = name }
            }
            if let phone {
                let outcome = await Self.blocking { () -> Result<[DuplicateGroup], Error> in
                    Result {
                        guard let adb = ADB.find() else { throw PhoneError.toolMissing }
                        return try DuplicateFinder.find(candidates, on: PhoneFiles(adb: adb, storage: phone), progress: report, isCancelled: { token.isCancelled })
                    }
                }
                dupRunning = false
                switch outcome {
                case .success(let groups): duplicates = groups
                case .failure(let error): notice = error.localizedDescription; return
                }
            } else {
                duplicates = await Task.detached(priority: .userInitiated) {
                    DuplicateFinder.find(candidates, progress: report, isCancelled: { token.isCancelled })
                }.value
                dupRunning = false
            }
            settle() // drops files that were deleted meanwhile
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
        if isPhone, let node {
            previewPhoneFile(node) { [weak self] in self?.quickLookURL = $0 }
            return
        }
        quickLookURL = node?.url
    }

    func openFile(_ node: FileNode) {
        if isPhone {
            previewPhoneFile(node) { [weak self] in
                FileActions.open($0)
                self?.toast = Toast(text: "Opened a copy. Changes to it aren't saved on the phone.")
            }
            return
        }
        FileActions.open(node.url)
    }
}
