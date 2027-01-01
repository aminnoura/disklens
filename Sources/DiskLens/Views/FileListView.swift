import SwiftUI
import DiskLensCore

/// Context-menu actions for one or more nodes.
struct NodeMenu: View {
    @Environment(AppModel.self) private var model
    let nodes: [FileNode]
    var onFilterLocation: ((FileNode) -> Void)? = nil

    var body: some View {
        if let n = nodes.first {
            if nodes.count == 1 && !model.isPhone {
                Button("Open") { model.openFile(n) }
                Menu("Open With") {
                    ForEach(FileActions.applications(for: n.url), id: \.self) { app in
                        Button(FileManager.default.displayName(atPath: app.path)) { FileActions.open(n.url, with: app) }
                    }
                }
                Button("Quick Look") { model.quickLook(n) }
            }
            if nodes.count == 1 && model.isPhone && !n.isDirectory {
                Button("Open a Copy") { model.openFile(n) }
                Button("Quick Look") { model.quickLook(n) }
            }
            if !model.isPhone { Button("Reveal in Finder") { FileActions.reveal(nodes.map(\.url)) } }
            Button(nodes.count == 1 ? "Copy Path" : "Copy \(nodes.count) Paths") { FileActions.copyPaths(nodes.map(\.url)) }
            Divider()
            if nodes.count == 1 {
                Button("Show in Explorer") { model.explore(n) }
                if let p = n.parent, let onFilterLocation {
                    Button("Only Show Files in “\(p.name)”") { onFilterLocation(p) }
                }
                if n.isDirectory && !model.isPhone { Button("Rescan Folder") { model.rescan(n) } }
            }
            if model.isPhone {
                if nodes.count == 1 { Divider() }
                Button("Copy to Mac…") { model.copyFromPhone(nodes) }
                if nodes.count == 1 && !model.isIPhone {
                    if n.isDirectory {
                        Button("Copy Files from Mac Here…") { model.copyToPhone(into: n) }
                        Button("New Folder Inside…") { model.askForName(.newFolder, at: n) }
                    }
                    if n.parent != nil { Button("Rename…") { model.askForName(.rename, at: n) } }
                }
                Divider()
                Button("Delete from Phone…", role: .destructive) { model.requestTrash(nodes) }
            } else {
                if nodes.count == 1 { Divider() }
                Button("Move to Trash…", role: .destructive) { model.requestTrash(nodes) }
            }
        }
    }
}

struct ExtOption: Identifiable, Hashable {
    let ext: String
    let size: Int64
    let count: Int
    var id: String { ext }
}

/// Sortable, filterable table of files with live totals and bulk actions.
struct FileListView: View {
    @Environment(AppModel.self) private var model
    let title: String
    let source: [FileNode]
    let sourceKey: String
    @Binding var filter: FileFilter
    var extensionOptions: [ExtOption]? = nil
    var showsLastUsed = false

    @State private var sortOrder = [KeyPathComparator(\FileNode.size, order: .reverse)]
    @State private var selection = Set<FileNode.ID>()
    @State private var rows: [FileNode] = []
    @State private var allMatched: [FileNode] = []
    @State private var matchedSize: Int64 = 0
    @State private var computing = true
    @State private var computedExts: [ExtOption] = []
    @State private var customization = TableColumnCustomization<FileNode>()

    private struct Key: Equatable {
        var filter: FileFilter
        var sort: [KeyPathComparator<FileNode>]
        var revision: Int
        var source: String
        var logical: Bool
        var maxRows: Int
    }

    private var key: Key {
        Key(filter: filter, sort: sortOrder, revision: model.revision, source: sourceKey, logical: model.logicalSizes, maxRows: model.maxRows)
    }

    private var selectedNodes: [FileNode] { rows.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            FilterBar(filter: $filter, extensionOptions: extensionOptions ?? computedExts)
            Divider()
            table
            Divider()
            statusBar
        }
        .searchable(text: $filter.search, placement: .toolbar, prompt: "Filter by name, or a path with /")
        .task(id: key) { await recompute() }
        .task(id: "\(sourceKey)-\(model.revision)") { if extensionOptions == nil { await computeExtensions() } }
        .onChange(of: selection) { model.currentSelection = selectedNodes }
        .onAppear {
            if showsLastUsed { customization[visibility: "lastUsed"] = .visible }
        }
        .onDisappear { model.currentSelection = []; model.currentList = [] }
    }

    private var sizeKey: KeyPath<FileNode, Int64> { model.logicalSizes ? \FileNode.logicalSize : \FileNode.size }

    private var table: some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder, columnCustomization: $customization) {
            TableColumn("Name", value: \.name) { n in
                HStack(spacing: 6) {
                    NodeIcon(node: n).frame(width: 16)
                    Text(n.name).lineLimit(1).truncationMode(.middle)
                }
                .help(n.path)
            }
            .width(min: 160, ideal: 280)
            .customizationID("name")

            TableColumn("Size", value: sizeKey) { n in
                Text(model.sizeText(n)).monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .help(ByteFormat.exact(model.size(n)))
            }
            .width(min: 70, ideal: 90)
            .customizationID("size")

            TableColumn("Kind", value: \.kindName) { n in
                Text(n.kindName).foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 110)
            .customizationID("kind")

            TableColumn("Type", value: \.ext) { n in
                Text(n.ext.isEmpty ? "—" : n.ext).foregroundStyle(.secondary).monospaced()
            }
            .width(min: 40, ideal: 60)
            .customizationID("ext")

            TableColumn("Folder", value: \.parentPath) { n in
                Text(n.parentPath).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    .help(n.parentPath)
            }
            .width(min: 120, ideal: 320)
            .customizationID("folder")

            TableColumn("Modified", value: \.modified) { n in
                Text(n.modified.shortText).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 80, ideal: 100)
            .customizationID("modified")

            TableColumn("Created", value: \.created) { n in
                Text(n.created.shortText).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 80, ideal: 100)
            .customizationID("created")
            .defaultVisibility(.hidden)

            TableColumn("Last Opened", value: \.accessed) { n in
                Text(n.accessed.shortText).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 80, ideal: 100)
            .customizationID("accessed")

            TableColumn("Last Used", value: \.lastUsed) { n in
                Text(n.lastUsed.shortText).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 80, ideal: 100)
            .customizationID("lastUsed")
            .defaultVisibility(.hidden)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: FileNode.ID.self) { ids in
            NodeMenu(nodes: rows.filter { ids.contains($0.id) }, onFilterLocation: { filter.location = $0 })
        } primaryAction: { ids in
            for n in rows where ids.contains(n.id) { model.openFile(n) }
        }
        .onKeyPress(.space) {
            guard let first = selectedNodes.first else { return .ignored }
            model.quickLook(model.quickLookURL == nil ? first : nil)
            return .handled
        }
        .overlay {
            if computing && rows.isEmpty {
                ProgressView().controlSize(.small)
            } else if !computing && rows.isEmpty {
                ContentUnavailableView(filter.isActive ? "No Matching Files" : "No Files",
                                       systemImage: "doc.text.magnifyingglass",
                                       description: Text(filter.isActive ? "Try removing a filter." : "Nothing here at the current detail level."))
            }
        }
    }

    private var statusBar: some View {
        let sel = selectedNodes
        let selSize = sel.reduce(Int64(0)) { $0 + model.size($1) }
        return HStack(spacing: 12) {
            Text("\(allMatched.count.formatted()) item\(allMatched.count == 1 ? "" : "s") · \(model.bytes(matchedSize))")
                .monospacedDigit()
                .help(ByteFormat.exact(matchedSize))
            if allMatched.count > rows.count {
                Text("showing the first \(rows.count.formatted()) by current sort")
                    .foregroundStyle(.secondary)
            }
            if computing { ProgressView().controlSize(.mini) }
            Spacer()
            if !sel.isEmpty {
                Text("\(sel.count) selected · \(model.bytes(selSize))").monospacedDigit()
            }
            if !sel.isEmpty && model.isPhone {
                Button { model.quickLook(sel.first) } label: { Label("Quick Look", systemImage: "eye") }
                Button { model.copyFromPhone(sel) } label: { Label("Copy to Mac…", systemImage: "square.and.arrow.down") }
                Button(role: .destructive) { model.requestTrash(sel) } label: { Label("Delete…", systemImage: "trash") }
                    .tint(.red)
            } else if !sel.isEmpty {
                Button { FileActions.reveal(sel.map(\.url)) } label: { Label("Reveal", systemImage: "folder") }
                Button { model.quickLook(sel.first) } label: { Label("Quick Look", systemImage: "eye") }
                Button(role: .destructive) { model.requestTrash(sel) } label: {
                    Label("Move to Trash…", systemImage: "trash")
                }
                .tint(.red)
            }
            Button { FileActions.exportCSV(allMatched, suggestedName: title, binary: model.binaryUnits) } label: {
                Label("Export CSV", systemImage: "square.and.arrow.up")
            }
            .disabled(allMatched.isEmpty)
        }
        .labelStyle(.titleAndIcon)
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func recompute() async {
        computing = true
        let src = source, f = filter, order = sortOrder, logical = model.logicalSizes, limit = max(100, model.maxRows)
        let out = await model.readTree { () -> ([FileNode], Int64) in
            let now = Date()
            var matched: [FileNode] = []
            var total: Int64 = 0
            for n in src where f.matches(n, logical: logical, now: now) {
                matched.append(n)
                total += n.size(logical: logical)
            }
            matched.sort(using: order)
            return (matched, total)
        }
        guard !Task.isCancelled else { return }
        allMatched = out.0
        rows = Array(out.0.prefix(limit))
        matchedSize = out.1
        computing = false
        let visible = Set(rows.map(\.id))
        selection = selection.filter { visible.contains($0) }
        model.currentList = allMatched
        model.currentListName = title
    }

    private func computeExtensions() async {
        let src = source
        computedExts = await model.readTree { () -> [ExtOption] in
            var d: [String: (Int64, Int)] = [:]
            for n in src { d[n.ext, default: (0, 0)].0 += n.size; d[n.ext, default: (0, 0)].1 += 1 }
            return d.map { ExtOption(ext: $0.key, size: $0.value.0, count: $0.value.1) }
                .sorted { $0.size > $1.size }.prefix(40).map { $0 }
        }
    }
}

/// Size, date, type and option filters with removable chips.
struct FilterBar: View {
    @Environment(AppModel.self) private var model
    @Binding var filter: FileFilter
    let extensionOptions: [ExtOption]
    @State private var showCustomSize = false
    @State private var customMinMB = ""
    @State private var customMaxMB = ""

    private let sizePresets: [Int64] = [1_000_000, 10_000_000, 100_000_000, 500_000_000, 1_000_000_000, 5_000_000_000, 10_000_000_000]
    private let dayPresets = [30, 90, 182, 365, 730, 1095]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Menu {
                    Button("Any Size") { filter.minSize = nil; filter.maxSize = nil }
                    Divider()
                    ForEach(sizePresets, id: \.self) { s in
                        Button("At least \(model.bytes(s))") { filter.minSize = s; filter.maxSize = nil }
                    }
                    Button("Smaller than \(model.bytes(1_000_000))") { filter.minSize = nil; filter.maxSize = 1_000_000 }
                    Divider()
                    Button("Custom Range…") { showCustomSize = true }
                } label: { Label("Size", systemImage: "arrow.up.and.down.text.horizontal") }
                .fixedSize()
                .popover(isPresented: $showCustomSize) { customSize }

                Menu {
                    Button("Any Time") { filter.modifiedOlderThanDays = nil; filter.ageBucket = nil }
                    Divider()
                    ForEach(dayPresets, id: \.self) { d in
                        Button("Not modified in \(FileFilter.daysText(d))") { filter.modifiedOlderThanDays = d }
                    }
                    Divider()
                    ForEach(0..<5, id: \.self) { b in
                        Button("Age: \(Categorizer.ageBucketTitles[b])") { filter.ageBucket = b }
                    }
                } label: { Label("Modified", systemImage: "calendar") }
                .fixedSize()

                Menu {
                    Button("Any Time") { filter.notUsedForDays = nil }
                    Divider()
                    ForEach(dayPresets, id: \.self) { d in
                        Button("Not opened in \(FileFilter.daysText(d))") { filter.notUsedForDays = d }
                    }
                } label: { Label("Last Opened", systemImage: "clock") }
                .fixedSize()

                Menu {
                    Button("All Types") { filter.extensions = [] }
                    Divider()
                    ForEach(extensionOptions) { o in
                        Toggle(isOn: Binding(
                            get: { filter.extensions.contains(o.ext) },
                            set: { on in if on { filter.extensions.insert(o.ext) } else { filter.extensions.remove(o.ext) } }
                        )) {
                            Text("\(o.ext.isEmpty ? "(no extension)" : "." + o.ext)   \(model.bytes(o.size)) · \(o.count.formatted())")
                        }
                    }
                } label: { Label("Type", systemImage: "doc.on.doc") }
                .fixedSize()

                Menu {
                    Toggle("Include Hidden Files", isOn: $filter.includeHidden)
                    Toggle("Include Packages (apps, libraries)", isOn: $filter.includePackages)
                    Toggle("Exclude Library Folders", isOn: $filter.excludeLibrary)
                } label: { Label("Options", systemImage: "slider.horizontal.3") }
                .fixedSize()

                Spacer()
                if filter.isActive {
                    Button("Clear Filters") { filter = FileFilter() }
                        .buttonStyle(.link)
                }
            }
            .menuStyle(.button)
            .fixedSize(horizontal: false, vertical: true)
            .controlSize(.small)

            let chips = filter.chips(format: model.bytes)
            if !chips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(chips) { chip in
                            HStack(spacing: 4) {
                                Text(chip.text).lineLimit(1)
                                Button { chip.clear(&filter) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var customSize: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Size range (MB)").font(.headline)
            HStack {
                TextField("Min", text: $customMinMB).frame(width: 90)
                Text("to")
                TextField("Max", text: $customMaxMB).frame(width: 90)
            }
            HStack {
                Spacer()
                Button("Apply") {
                    filter.minSize = Double(customMinMB).map { Int64($0 * 1_000_000) }
                    filter.maxSize = Double(customMaxMB).map { Int64($0 * 1_000_000) }
                    showCustomSize = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding()
    }
}
