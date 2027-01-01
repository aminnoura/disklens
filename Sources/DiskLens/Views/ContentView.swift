import SwiftUI
import QuickLook
import DiskLensCore

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 340)
        } detail: {
            ZStack {
                detail
                // Only until the first results arrive, a few seconds later.
                if model.isScanning && model.result == nil { ScanProgressView() }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if let job = model.phoneJob { PhoneJobBar(job: job) }
                    if model.isScanning && model.result != nil { ScanBar() }
                }
            }
        }
        .toolbar { MainToolbar() }
        .navigationTitle(model.result == nil ? "DiskLens" : model.scanRootName)
        .navigationSubtitle(subtitle)
        .sheet(item: $model.trashRequest) { req in TrashConfirmSheet(request: req) }
        .sheet(item: $model.uninstallRequest) { UninstallSheet(request: $0) }
        .quickLookPreview($model.quickLookURL)
        .overlay(alignment: .bottom) { ToastView() }
        .overlay(alignment: .top) {
            if let busy = model.busyMessage {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(busy) }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
            }
        }
        .alert(model.namePrompt?.kind == .rename ? "Rename" : "New Folder",
               isPresented: Binding(get: { model.namePrompt != nil }, set: { if !$0 { model.namePrompt = nil } }), presenting: model.namePrompt) { prompt in
            TextField("Name", text: $model.nameText)
            Button(prompt.kind == .rename ? "Rename" : "Create") { model.applyName(prompt) }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text(prompt.kind == .rename ? prompt.path : "In \(prompt.path)")
        }
        .alert("DiskLens", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK") { model.notice = nil }
        } message: {
            Text(model.notice ?? "")
        }
    }

    private var subtitle: String {
        guard let r = model.result else { return "" }
        let when = r.date.formatted(date: .abbreviated, time: .shortened)
        if model.isFillingIn { return "Scanning. Showing results so far." }
        if model.isPartial { return "Partial scan from \(when)" }
        switch model.followState {
        case .live: return model.isReconnected ? "Up to date, judging by the disk's used space" : "Up to date"
        case .catchingUp: return "Checking what changed since \(when)…"
        case .off: break
        }
        return model.fromCache ? "Saved scan from \(when)" : "Scanned \(when)"
    }

    @ViewBuilder private var detail: some View {
        if let result = model.result, model.index != nil {
            switch model.sidebar ?? .overview {
            case .overview: OverviewView(result: result)
            case .explore: ExploreView()
            case .category(let c): CategoryView(category: c).id(c)
            case .largestFiles: LargestFilesView()
            case .largestFolders: LargestFoldersView()
            case .oldLarge: OldLargeView()
            case .duplicates: DuplicatesView()
            case .cleanup: CleanupView()
            case .emptyFolders: EmptyFoldersView()
            case .phoneApps: PhoneAppsView()
            }
        } else if !model.isScanning {
            WelcomeView()
        } else {
            Color.clear
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.sidebar) {
            Section(model.isPhone ? "Phone" : "Disk") {
                Label("Overview", systemImage: model.isPhone ? "candybarphone" : "internaldrive").tag(SidebarItem.overview)
                Label("Explore", systemImage: "chart.pie").tag(SidebarItem.explore)
                if model.isPhone { Label("Apps", systemImage: "app.badge").tag(SidebarItem.phoneApps) }
            }
            if let r = model.result {
                Section("Categories") {
                    ForEach(categories(r), id: \.self) { c in
                        HStack {
                            Label { Text(c.title) } icon: { Image(systemName: c.symbol).foregroundStyle(c.color) }
                            Spacer()
                            Text(model.bytes(model.categoryTotal(c))).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .tag(SidebarItem.category(c))
                    }
                }
            }
            Section("Free Up Space") {
                Label("Largest Files", systemImage: "doc.badge.arrow.up").tag(SidebarItem.largestFiles)
                Label("Largest Folders", systemImage: "folder.badge.plus").tag(SidebarItem.largestFolders)
                Label("Old & Large", systemImage: "clock.badge.exclamationmark").tag(SidebarItem.oldLarge)
                HStack {
                    Label("Cleanup Suggestions", systemImage: "sparkles")
                    Spacer()
                    let total = model.cleanup.reduce(Int64(0)) { $0 + $1.total }
                    if total > 0 { Text(model.bytes(total)).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
                }
                .tag(SidebarItem.cleanup)
                // An iPhone can't compare files, and shows no empty folders.
                if !model.isIPhone {
                    Label("Duplicates", systemImage: "doc.on.doc").tag(SidebarItem.duplicates)
                    Label("Empty Folders", systemImage: "folder").tag(SidebarItem.emptyFolders)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            if !model.hasFullDiskAccess && !model.isPhone {
                Button { Permissions.openFullDiskAccessSettings() } label: {
                    Label("Grant Full Disk Access", systemImage: "lock.shield")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.regular)
                .padding(10)
                .help("Without it, some folders can't be read and are counted as unscanned.")
            }
        }
    }

    private func categories(_ r: ScanResult) -> [FileCategory] {
        FileCategory.allCases.filter { r.stats.category($0).size > 0 }
            .sorted { model.categoryTotal($0) > model.categoryTotal($1) }
    }
}

// MARK: - Toolbar

struct MainToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Menu {
                Section("Disks") {
                    ForEach(model.volumes) { v in
                        Button {
                            model.open(v.isRoot ? "/" : v.path)
                        } label: {
                            Label("\(v.name) — \(model.bytes(v.free)) free of \(model.bytes(v.total))", systemImage: v.symbol)
                        }
                    }
                }
                Section("Phones") {
                    ForEach(model.phones) { p in
                        Button { model.open(p.root) } label: {
                            Label(p.total > 0 ? "\(p.name) — \(model.bytes(p.available)) free of \(model.bytes(p.total))" : "\(p.name) — photos and videos", systemImage: p.isMain ? "candybarphone" : "sdcard")
                        }
                    }
                    if model.phoneConnections.contains(where: { $0.state == "unauthorized" }) {
                        Text("Allow USB debugging on your phone to see it here")
                    }
                    if model.phones.isEmpty { Button("Connect a Phone…") { model.showPhoneHelp() } }
                }
                Section("Folders") {
                    Button { model.open(NSHomeDirectory()) } label: { Label("Home Folder", systemImage: "house") }
                    Button { model.chooseFolderAndScan() } label: { Label("Choose Folder…", systemImage: "folder") }
                }
                Divider()
                Button("Refresh Disk List") { model.refreshVolumes(); Task { await model.refreshPhones(force: true) } }
            } label: {
                Label(model.scanRootName, systemImage: model.isPhone ? "candybarphone" : "internaldrive")
                    .labelStyle(.titleAndIcon)
            }
            .help("Choose a disk or folder to scan")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Picker("Units", selection: Binding(get: { model.binaryUnits }, set: { model.binaryUnits = $0 })) {
                    Text("Decimal (GB, like Finder)").tag(false)
                    Text("Binary (GiB)").tag(true)
                }
                Picker("Size", selection: Binding(get: { model.logicalSizes }, set: { model.logicalSizes = $0 })) {
                    Text("Space on disk (allocated)").tag(false)
                    Text("File size (logical)").tag(true)
                }
            } label: {
                Label("View Options", systemImage: "ruler")
            }
            .help("Units and how sizes are measured")

            if model.isScanning {
                Button { model.cancelScan() } label: { Label("Stop", systemImage: "stop.circle") }
                    .disabled(model.isStopping)
            } else {
                Button { model.checkForChanges() } label: { Label("Check for Changes", systemImage: "arrow.clockwise") }
                    .help("Check \(model.scanRootName) for changes (⌘R). To read everything again, press ⇧⌘R.")
            }
        }
    }
}

// MARK: - Progress, welcome, toast

/// Progress of a scan that runs while the app is in use.
struct ScanBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let p = model.progress
        let root = model.scanJob?.root ?? ""
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text(model.isFillingIn ? "Scanning. Results fill in as it goes." : "Scanning \(model.name(of: root)) in the background")
                    .fontWeight(.medium).lineLimit(1)
                if let used = model.scanUsedBytes, let f = ScanMeter.fraction(measured: p.bytes, used: used) {
                    ProgressView(value: f).frame(width: 140)
                    Text("About \(Int(f * 100))%").monospacedDigit()
                }
                Text("\(p.files.formatted()) files · \(model.bytes(p.bytes))").monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                Text(p.currentPath).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !model.isFillingIn, model.scanJob?.result != nil { Button("Show") { model.open(root) } }
                Button(model.isStopping ? "Stopping…" : "Stop") { model.cancelScan() }.disabled(model.isStopping)
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .background(.bar)
    }
}

struct ScanProgressView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let p = model.progress
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text("Scanning \(model.scanRootName)").font(.title2.weight(.semibold))
            if let used = model.scanUsedBytes, let f = ScanMeter.fraction(measured: p.bytes, used: used) {
                VStack(spacing: 4) {
                    ProgressView(value: f)
                    Text("About \(Int(f * 100))% of \(model.bytes(used)) used")
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
                .frame(maxWidth: 400)
                .help("Based on space measured. Folders full of small files take longer than their size suggests.")
            }
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                GridRow { Text("Files").foregroundStyle(.secondary); Text(p.files.formatted()).monospacedDigit() }
                GridRow { Text("Folders").foregroundStyle(.secondary); Text(p.dirs.formatted()).monospacedDigit() }
                GridRow { Text("Measured").foregroundStyle(.secondary); Text(model.bytes(p.bytes)).monospacedDigit() }
                GridRow { Text("Speed").foregroundStyle(.secondary); Text("\(Int(model.scanMeter.rate).formatted()) items/s").monospacedDigit() }
                GridRow {
                    Text("Elapsed").foregroundStyle(.secondary)
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(Duration.seconds(ctx.date.timeIntervalSince(model.scanStarted)).formatted(.time(pattern: .minuteSecond)))
                            .monospacedDigit()
                    }
                }
            }
            Text(p.currentPath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 480)
            if model.scanMeter.idle >= 10 {
                Text("No new items for \(Int(model.scanMeter.idle)) s. DiskLens may be reading a very large folder, or the disk is slow to respond.")
                    .font(.callout).foregroundStyle(.orange).multilineTextAlignment(.center)
            }
            Button(model.isStopping ? "Stopping…" : "Stop Scan") { model.cancelScan() }
                .keyboardShortcut(.cancelAction)
                .disabled(model.isStopping)
                .help("Stop and show what was scanned so far")
        }
        .padding(28)
        .frame(width: 540)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(radius: 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.12))
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "chart.pie.fill")
                .font(.system(size: 64))
                .foregroundStyle(.linearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
            Text("See exactly where your disk space goes").font(.largeTitle.weight(.semibold))
            Text("DiskLens measures every file, groups it by type and location, and shows what you can safely remove.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
            if let root = model.volumes.first(where: \.isRoot) {
                CapacityMiniBar(volume: root).frame(maxWidth: 520)
            }
            HStack(spacing: 12) {
                Button { model.open("/") } label: {
                    Label("Scan Entire Disk", systemImage: "internaldrive").padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Button { model.open(NSHomeDirectory()) } label: { Label("Scan Home Folder", systemImage: "house") }
                    .controlSize(.large)
                Button { model.chooseFolderAndScan() } label: { Label("Choose Folder…", systemImage: "folder") }
                    .controlSize(.large)
                ForEach(model.phones.filter(\.isMain)) { p in
                    Button { model.open(p.root) } label: { Label("Scan \(p.name)", systemImage: "candybarphone") }
                        .controlSize(.large)
                }
            }
            if !model.hasFullDiskAccess {
                GroupBox {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "lock.shield").font(.title2).foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("For complete results, grant Full Disk Access").font(.headline)
                            Text("Without it, macOS hides Mail, Messages, Safari and some app data. Those bytes still count, but appear as “System & unscanned”. Open System Settings › Privacy & Security › Full Disk Access, add DiskLens, then relaunch it.")
                                .font(.callout).foregroundStyle(.secondary)
                            Button("Open Full Disk Access Settings") { Permissions.openFullDiskAccessSettings() }
                        }
                    }
                    .padding(6)
                }
                .frame(maxWidth: 560)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct CapacityMiniBar: View {
    @Environment(AppModel.self) private var model
    let volume: VolumeInfo
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(volume.name).font(.headline)
                Spacer()
                Text("\(model.bytes(volume.used)) used · \(model.bytes(volume.free)) free of \(model.bytes(volume.total))")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            GeometryReader { g in
                let t = Double(max(1, volume.total))
                HStack(spacing: 0) {
                    Rectangle().fill(Color.accentColor).frame(width: g.size.width * Double(volume.used) / t)
                    Rectangle().fill(Palette.purgeable).frame(width: g.size.width * Double(volume.purgeable) / t)
                    Rectangle().fill(Palette.free)
                }
                .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .frame(height: 12)
        }
    }
}

struct ToastView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let t = model.toast {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(t.text)
                if t.canUndo {
                    Button("Undo") { model.undoTrash() }
                        .keyboardShortcut("z", modifiers: [.command, .option])
                }
                Button { model.toast = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .shadow(radius: 8)
            .padding(.bottom, 44)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task(id: t.id) {
                try? await Task.sleep(for: .seconds(t.canUndo ? 12 : 5))
                if model.toast?.id == t.id { model.toast = nil }
            }
        }
    }
}

// MARK: - Trash confirmation

struct TrashConfirmSheet: View {
    @Environment(AppModel.self) private var model
    let request: TrashRequest
    @State private var confirmPermanent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "trash.circle.fill").font(.system(size: 40)).foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.phone != nil
                         ? "Delete \(request.items.count) item\(request.items.count == 1 ? "" : "s") from \(request.phone?.name ?? "")?"
                         : request.permanentOnly
                         ? "Permanently delete \(request.items.count) item\(request.items.count == 1 ? "" : "s") from the Trash?"
                         : "Move \(request.items.count) item\(request.items.count == 1 ? "" : "s") to the Trash?")
                        .font(.title3.weight(.semibold))
                    Text("\(request.isIncomplete ? "At least " : "")\(model.bytes(request.total)) · \(ByteFormat.exact(request.total))")
                        .foregroundStyle(.secondary).monospacedDigit()
                }
            }
            List(request.items) { item in
                HStack {
                    Image(systemName: item.node?.isFolder == true ? "folder.fill" : "doc.fill").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name).lineLimit(1)
                        Text((item.path as NSString).deletingLastPathComponent).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.head)
                    }
                    Spacer()
                    Text((item.isIncomplete ? "≥ " : "") + model.bytes(item.size)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 160, maxHeight: 320)
            if request.isIncomplete {
                Label("Folders marked ≥ weren't fully scanned. They may hold more files than DiskLens shows.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
            if let phone = request.phone, request.items.contains(where: { $0.path.hasPrefix(phone.path + "/Android/") && !model.isSafeToClean($0.path) }) {
                Label("Some of these items belong to apps, which may lose downloads or other data.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
            if request.addedParts > 0 {
                Label("\(request.addedParts) related file\(request.addedParts == 1 ? " was" : "s were") added, such as edits or the video of a Live Photo, because an iPhone deletes them together with the photo.", systemImage: "link")
                    .font(.callout)
            }
            Text(request.phone != nil
                 ? "Phones have no Trash that DiskLens can use, so deleting can't be undone. To keep the files, copy them to your Mac first: DiskLens then deletes only the files whose copies match."
                 : request.permanentOnly
                 ? "This frees the space right away and can't be undone."
                 : "Items in the Trash still use space until you empty it. You can undo this right after.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                if request.phone != nil {
                    Button("Delete Permanently…", role: .destructive) { confirmPermanent = true }
                }
                if !request.permanentOnly {
                    Button("Delete Immediately…", role: .destructive) { confirmPermanent = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { model.trashRequest = nil }
                    .keyboardShortcut(.cancelAction)
                if request.phone != nil {
                    Button("Copy to Mac, Then Delete…") { model.moveFromPhone(request) }
                        .keyboardShortcut(.defaultAction)
                } else if request.permanentOnly {
                    Button("Delete Permanently", role: .destructive) { confirmPermanent = true }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Move to Trash") { model.performTrash(request, permanently: false) }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .confirmationDialog("Delete \(request.items.count) item\(request.items.count == 1 ? "" : "s") permanently?",
                            isPresented: $confirmPermanent) {
            Button("Delete Permanently", role: .destructive) { model.performTrash(request, permanently: true) }
        } message: {
            Text("This frees \(request.isIncomplete ? "at least " : "")\(model.bytes(request.total)) now and can't be undone.")
        }
    }
}
