import SwiftUI
import DiskLensCore

// MARK: - Largest folders

struct LargestFoldersView: View {
    @Environment(AppModel.self) private var model
    @State private var sortOrder = [KeyPathComparator(\FileNode.size, order: .reverse)]
    @State private var selection = Set<FileNode.ID>()
    @State private var search = ""
    @State private var leavesOnly = false

    var body: some View {
        let _ = model.revision
        let rows = computeRows()
        VStack(spacing: 0) {
            PageHeader(title: "Largest Folders", symbol: "folder.badge.plus",
                       subtitle: "Folders ranked by everything inside them. “Files directly inside” shows the space that isn't in a subfolder.")
            HStack {
                Toggle("Hide folders whose space is mostly in one subfolder", isOn: $leavesOnly)
                Spacer()
                Text("\(rows.count.formatted()) folders").foregroundStyle(.secondary)
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.bottom, 8)
            Divider()
            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Name", value: \.name) { n in
                    HStack(spacing: 6) { NodeIcon(node: n).frame(width: 16); Text(n.name).lineLimit(1) }.help(n.path)
                }
                .width(min: 160, ideal: 240)
                TableColumn("Size", value: model.logicalSizes ? \FileNode.logicalSize : \FileNode.size) { n in
                    Text(model.sizeText(n)).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                        .help(ByteFormat.exact(model.size(n)))
                }
                .width(min: 70, ideal: 90)
                TableColumn("Files Directly Inside", value: \.directSize) { n in
                    Text(model.bytes(n.directSize)).monospacedDigit().foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 90, ideal: 120)
                TableColumn("Files", value: \.fileCount) { n in Text(Int(n.fileCount).formatted()).monospacedDigit().foregroundStyle(.secondary) }
                    .width(min: 50, ideal: 80)
                TableColumn("Path", value: \.parentPath) { n in
                    Text(n.parentPath).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
                .width(min: 120, ideal: 320)
                TableColumn("Modified", value: \.modified) { n in Text(n.modified.shortText).foregroundStyle(.secondary) }
                    .width(min: 80, ideal: 100)
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .contextMenu(forSelectionType: FileNode.ID.self) { ids in
                NodeMenu(nodes: rows.filter { ids.contains($0.id) })
            } primaryAction: { ids in
                if let n = rows.first(where: { ids.contains($0.id) }) { model.explore(n) }
            }
            .onChange(of: selection) { model.currentSelection = rows.filter { selection.contains($0.id) } }
            .onChange(of: model.revision) { selection.formIntersection(computeRows().map(\.id)) }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Filter folders")
    }

    private func computeRows() -> [FileNode] {
        var src = model.index?.folders ?? []
        if leavesOnly {
            src = src.filter { f in
                let biggest = f.children.lazy.filter(\.isFolder).map(\.size).max() ?? 0
                return Double(biggest) < Double(f.size) * 0.5
            }
        }
        if !search.isEmpty {
            src = src.filter { $0.name.localizedCaseInsensitiveContains(search) || (search.contains("/") && $0.path.localizedCaseInsensitiveContains(search)) }
        }
        let head = Array(src.prefix(max(100, model.maxRows)))
        return head.sorted(using: sortOrder)
    }
}

// MARK: - Duplicates

struct DuplicatesView: View {
    @Environment(AppModel.self) private var model
    @State private var selected = Set<ObjectIdentifier>()

    var body: some View {
        @Bindable var model = model
        let groups = model.duplicates
        let selectedNodes = groups.flatMap(\.files).filter { selected.contains(ObjectIdentifier($0)) }
        VStack(spacing: 0) {
            PageHeader(title: "Duplicates", symbol: "doc.on.doc",
                       subtitle: model.isPhone
                           ? "Files with identical content. The phone compares them itself with SHA-256, so nothing is copied to your Mac."
                           : "Files with identical content, found by size, then a quick hash, then a full SHA-256 comparison. Copies that are APFS clones may not use extra space.")
            HStack(spacing: 12) {
                Stepper("Minimum size: \(model.bytes(Int64(model.duplicateMinMB) * 1_000_000))", value: $model.duplicateMinMB, in: 1...100_000)
                    .disabled(model.dupRunning)
                if model.dupRunning {
                    ProgressView(value: model.dupProgress).frame(width: 160)
                    Text(model.dupStatus).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220)
                    Button("Stop") { model.cancelDuplicates() }
                } else {
                    Button { selected = []; model.findDuplicates() } label: {
                        Label(model.dupSearched ? "Search Again" : "Find Duplicates", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
            Divider()

            if groups.isEmpty {
                ContentUnavailableView {
                    Label(model.dupSearched ? "No Duplicates Found" : "Find Identical Files", systemImage: "doc.on.doc")
                } description: {
                    Text(model.dupSearched ? "No identical files above the minimum size." : "Click Find Duplicates to compare file contents. It reads only files that share an exact size.")
                }
                .frame(maxHeight: .infinity)
            } else {
                HStack(spacing: 10) {
                    let wasted = groups.reduce(Int64(0)) { $0 + $1.wasted }
                    Text("\(groups.count.formatted()) groups · \(model.bytes(wasted)) in extra copies").font(.headline)
                    Spacer()
                    Menu("Auto-Select") {
                        if model.isPhone {
                            Button("Copies in app folders, if there is one elsewhere") { selectAppCopies() }
                            Divider()
                        }
                        Button("All but the newest copy") { autoSelect(keepNewest: true) }
                        Button("All but the oldest copy") { autoSelect(keepNewest: false) }
                        Divider()
                        Button("Clear selection") { selected = [] }
                    }
                    .fixedSize()
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                List {
                    ForEach(groups) { g in
                        Section {
                            ForEach(g.files) { f in
                                HStack(spacing: 8) {
                                    Toggle("", isOn: binding(f)).labelsHidden().toggleStyle(.checkbox)
                                    NodeIcon(node: f).frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(f.name).lineLimit(1)
                                        Text(f.parentPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                                    }
                                    Spacer()
                                    Text(f.modified.shortText).font(.caption).foregroundStyle(.secondary)
                                    if !model.isPhone { Button { FileActions.reveal([f.url]) } label: { Image(systemName: "folder") }.buttonStyle(.borderless).help("Reveal in Finder") }
                                    Button { model.quickLook(f) } label: { Image(systemName: "eye") }.buttonStyle(.borderless).help("Quick Look")
                                }
                                .contextMenu { NodeMenu(nodes: [f]) }
                            }
                        } header: {
                            HStack {
                                Text(g.files.first?.name ?? "").fontWeight(.semibold)
                                Spacer()
                                Text("\(g.files.count) copies · \(model.bytes(g.fileSize)) each · \(model.bytes(g.wasted)) extra")
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Divider()
                SelectionBar(nodes: selectedNodes, warning: allCopiesSelected(groups) ? "Every copy of at least one file is selected." : nil)
                    .onChange(of: model.revision) { selected.formIntersection(model.duplicates.flatMap(\.files).map(ObjectIdentifier.init)) }
            }
        }
    }

    private func binding(_ f: FileNode) -> Binding<Bool> {
        Binding(get: { selected.contains(ObjectIdentifier(f)) },
                set: { on in if on { selected.insert(ObjectIdentifier(f)) } else { selected.remove(ObjectIdentifier(f)) } })
    }

    private func autoSelect(keepNewest: Bool) {
        var s = Set<ObjectIdentifier>()
        for g in model.duplicates {
            let sorted = g.files.sorted { keepNewest ? $0.modified > $1.modified : $0.modified < $1.modified }
            for f in sorted.dropFirst() { s.insert(ObjectIdentifier(f)) }
        }
        selected = s
    }

    /// Apps such as messengers keep their own copies of photos and videos. The ones elsewhere are kept.
    private func selectAppCopies() {
        guard let base = model.result?.root.path else { return }
        selected = Set(model.duplicates.flatMap { g -> [FileNode] in
            let inApps = g.files.filter { $0.path.hasPrefix(base + "/Android/") }
            return inApps.count < g.files.count ? inApps : []
        }.map(ObjectIdentifier.init))
    }

    private func allCopiesSelected(_ groups: [DuplicateGroup]) -> Bool {
        groups.contains { g in g.files.allSatisfy { selected.contains(ObjectIdentifier($0)) } }
    }
}

/// Bottom bar with the selection total and a trash button.
struct SelectionBar: View {
    @Environment(AppModel.self) private var model
    let nodes: [FileNode]
    var warning: String? = nil

    var body: some View {
        let total = nodes.reduce(Int64(0)) { $0 + $1.size }
        HStack {
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }
            Spacer()
            Text("\(nodes.count) selected · \(model.bytes(total))").monospacedDigit()
            Button(role: .destructive) { model.requestTrash(nodes) } label: { Label(model.isPhone ? "Delete from Phone…" : "Move to Trash…", systemImage: "trash") }
                .disabled(nodes.isEmpty)
                .tint(.red)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

// MARK: - Cleanup suggestions

struct CleanupView: View {
    @Environment(AppModel.self) private var model
    @State private var selected = Set<ObjectIdentifier>()
    @State private var expanded: Set<String> = {
        // `--expand simulators` opens a card on launch.
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--expand"), i + 1 < a.count { return [a[i + 1]] }
        return []
    }()

    var body: some View {
        let suggestions = model.cleanup
        let selectable = suggestions.filter { $0.id != "trash" }.flatMap(\.items)
        let selectedNodes = selectable.filter { selected.contains(ObjectIdentifier($0)) }
        VStack(spacing: 0) {
            PageHeader(title: "Cleanup Suggestions", symbol: "sparkles",
                       subtitle: "Places that usually hold space you can reclaim. Review each one; nothing is removed until you confirm.")
            Divider()
            if suggestions.isEmpty {
                ContentUnavailableView("No Suggestions", systemImage: "checkmark.seal",
                                       description: Text(model.isPhone ? "Nothing obvious to clean up on this \(model.phoneWord)."
                                                         : "Nothing obvious to clean up in this scan. Scan your home folder or the whole disk to find more."))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        let total = suggestions.reduce(Int64(0)) { $0 + $1.total }
                        Text("Up to \(model.bytes(total)) could be reclaimed").font(.title3.weight(.semibold))
                        ForEach(suggestions) { s in card(s) }
                    }
                    .padding(12)
                }
                Divider()
                SelectionBar(nodes: selectedNodes)
                    .onChange(of: model.revision) { selected = selected.intersection(selectable.filter(model.isInTree).map(ObjectIdentifier.init)) }
            }
        }
    }

    private func card(_ s: CleanupSuggestion) -> some View {
        let isOpen = expanded.contains(s.id)
        let allSelected = s.items.allSatisfy { selected.contains(ObjectIdentifier($0)) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: s.symbol).font(.title2).foregroundStyle(.tint).frame(width: 32)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(s.title).font(.headline)
                        Pill(text: s.risk.title, color: s.risk == .safe ? .green : s.risk == .review ? .orange : .red)
                    }
                    Text(s.detail).font(.callout).foregroundStyle(.secondary)
                    if let tip = s.tip { Text(.init(tip)).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text(model.bytes(s.total)).font(.title3.weight(.semibold)).monospacedDigit()
                    Text("\(s.items.count) item\(s.items.count == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button(isOpen ? "Hide Items" : "Review Items") {
                    if isOpen { expanded.remove(s.id) } else { expanded.insert(s.id) }
                }
                if s.id == "trash" {
                    Button("Empty Trash…") { model.emptyTrashRequest() }
                } else {
                    Button(allSelected ? "Deselect All" : "Select All") {
                        for i in s.items {
                            if allSelected { selected.remove(ObjectIdentifier(i)) } else { selected.insert(ObjectIdentifier(i)) }
                        }
                    }
                }
            }
            .controlSize(.small)
            if isOpen {
                VStack(spacing: 2) {
                    ForEach(s.items.prefix(300)) { n in
                        HStack(spacing: 8) {
                            if s.id != "trash" {
                                Toggle("", isOn: Binding(get: { selected.contains(ObjectIdentifier(n)) },
                                                         set: { on in if on { selected.insert(ObjectIdentifier(n)) } else { selected.remove(ObjectIdentifier(n)) } }))
                                    .labelsHidden().toggleStyle(.checkbox)
                            }
                            NodeIcon(node: n).frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(n.name).lineLimit(1)
                                if !model.isPhone {
                                    InsightText(path: n.path)
                                } else if let app = PhoneApps.owner(ofPath: n.path) {
                                    Text(app).font(.caption.weight(.medium))
                                }
                                Text(n.parentPath.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(.caption2).foregroundStyle(.tertiary)
                                    .lineLimit(1).truncationMode(.head)
                            }
                            Spacer()
                            Text(n.lastActivity.relativeText).font(.caption).foregroundStyle(.secondary)
                            Text(model.sizeText(n)).monospacedDigit().frame(width: 80, alignment: .trailing)
                        }
                        .padding(.vertical, 4)
                        .contextMenu { NodeMenu(nodes: [n]) }
                        Divider().opacity(0.4)
                    }
                    if s.items.count > 300 { Text("+ \(s.items.count - 300) more").font(.caption).foregroundStyle(.secondary) }
                }
                .padding(.leading, 44)
            }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Empty folders

struct EmptyFolder: Identifiable, Hashable {
    let path: String
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var parent: String { (path as NSString).deletingLastPathComponent }
}

struct EmptyFoldersView: View {
    @Environment(AppModel.self) private var model
    @State private var includeSystem = false
    @State private var selection = Set<String>()

    var body: some View {
        let _ = model.revision
        let rows = folders()
        VStack(spacing: 0) {
            PageHeader(title: "Empty Folders", symbol: "folder",
                       subtitle: "Folders with nothing inside (or only a .DS_Store file). They take almost no space but add clutter.")
            HStack {
                Toggle(model.isPhone ? "Include app and hidden folders" : "Include Library, hidden and system folders", isOn: $includeSystem)
                Spacer()
                Text("\(rows.count.formatted()) folders").foregroundStyle(.secondary)
                Button("Select All") { selection = Set(rows.map(\.id)) }
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.bottom, 8)
            Divider()
            Table(rows, selection: $selection) {
                TableColumn("Name") { (f: EmptyFolder) in
                    HStack { Image(systemName: "folder").foregroundStyle(.secondary); Text(f.name) }
                }
                .width(min: 140, ideal: 220)
                TableColumn("Location") { (f: EmptyFolder) in
                    Text(f.parent.replacingOccurrences(of: NSHomeDirectory(), with: "~")).foregroundStyle(.secondary).truncationMode(.head)
                }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if model.isPhone {
                    Button("Copy Path") { FileActions.copyPaths(ids.map { URL(fileURLWithPath: $0) }) }
                    Button("Delete from Phone…", role: .destructive) { model.requestTrash(items: ids.map { TrashItem(path: $0) }) }
                } else {
                    Button("Reveal in Finder") { FileActions.reveal(ids.map { URL(fileURLWithPath: $0) }) }
                    Button("Move to Trash…", role: .destructive) { model.requestTrash(items: ids.map { TrashItem(path: $0) }) }
                }
            } primaryAction: { ids in
                if !model.isPhone { FileActions.reveal(ids.map { URL(fileURLWithPath: $0) }) }
            }
            Divider()
            HStack {
                Spacer()
                Text("\(selection.count) selected")
                Button(role: .destructive) {
                    model.requestTrash(items: selection.map { TrashItem(path: $0) })
                    selection = []
                } label: { Label(model.isPhone ? "Delete from Phone…" : "Move to Trash…", systemImage: "trash") }
                    .disabled(selection.isEmpty)
                    .tint(.red)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    private func folders() -> [EmptyFolder] {
        let all = model.result?.stats.emptyDirs ?? []
        let home = NSHomeDirectory()
        return all.filter { p in
            if FileActions.isProtected(p) { return false }
            if let phone = model.phone(for: model.scanRoot), PhoneFiles.isProtected(p, in: phone) { return false }
            if includeSystem { return true }
            if model.isPhone { return !p.contains("/Android/") && !p.contains("/.") }
            return p.hasPrefix(home + "/") && !p.hasPrefix(home + "/Library/") && !p.contains("/.")
        }
        .sorted()
        .map(EmptyFolder.init(path:))
    }
}
