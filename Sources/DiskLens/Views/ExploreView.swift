import SwiftUI
import DiskLensCore

struct ExploreView: View {
    @Environment(AppModel.self) private var model
    @State private var hover: HoverInfo?

    var body: some View {
        if let node = model.exploreNode {
            VStack(spacing: 0) {
                header(node)
                Divider()
                HStack(spacing: 0) {
                    Group {
                        switch model.exploreMode {
                        case .sunburst: SunburstChart(root: node, hover: $hover).padding(12)
                        case .treemap: TreemapChart(root: node, hover: $hover).padding(8)
                        case .list: ChildrenTable(node: node)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    ExploreSidePanel(node: node, hover: $hover)
                        .frame(width: 330)
                }
            }
        } else {
            ContentUnavailableView("Nothing to explore", systemImage: "chart.pie")
        }
    }

    private func header(_ node: FileNode) -> some View {
        @Bindable var model = model
        return HStack(spacing: 10) {
            ControlGroup {
                Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(model.backStack.isEmpty).help("Back (⌘[)")
                Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(model.forwardStack.isEmpty).help("Forward (⌘])")
                Button { model.goUp() } label: { Image(systemName: "arrow.up") }
                    .disabled(node.parent == nil).help("Enclosing folder (⌘↑)")
            }
            .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(node.lineage.enumerated()), id: \.offset) { i, n in
                        if i > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary) }
                        Button(i == 0 ? model.scanRootName : n.name) { model.explore(n) }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(n === node ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 4))
                            .fontWeight(n === node ? .semibold : .regular)
                    }
                }
            }
            Spacer()
            Picker("View", selection: $model.exploreMode) {
                ForEach(ExploreMode.allCases) { m in Label(m.rawValue, systemImage: m.symbol).tag(m) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if model.isPhone && !model.isIPhone {
                Menu {
                    Button("Copy Files from Mac Here…") { model.copyToPhone(into: node) }
                    Button("New Folder…") { model.askForName(.newFolder, at: node) }
                } label: { Image(systemName: "plus") }
                    .fixedSize()
                    .help("Add to this folder")
            }
            Button { model.rescan(node) } label: { Image(systemName: "arrow.clockwise") }
                .help(model.isPhone ? "Rescan the phone" : "Rescan this folder")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// Details for the hovered/selected item plus the folder's contents.
struct ExploreSidePanel: View {
    @Environment(AppModel.self) private var model
    let node: FileNode
    @Binding var hover: HoverInfo?

    var body: some View {
        let _ = model.revision
        VStack(alignment: .leading, spacing: 0) {
            InfoCard(info: hover, fallback: model.exploreSelection ?? node, folder: node)
                .padding(12)
            Divider()
            HStack {
                Text("Contents").font(.headline)
                Spacer()
                Text("\(node.itemCount.formatted()) items").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            ScrollView {
                LazyVStack(spacing: 2) {
                    let kids = node.children.sorted { model.size($0) > model.size($1) }
                    let top = kids.first.map { model.size($0) } ?? 1
                    ForEach(kids) { k in
                        NodeRow(node: k, total: top) {
                            if k.isDirectory && !k.children.isEmpty { model.explore(k) } else { model.exploreSelection = k }
                        }
                        .onHover { inside in
                            hover = inside ? HoverInfo(node: k, parent: node, size: model.size(k), count: k.isFolder ? k.itemCount : 1) : nil
                        }
                    }
                    if node.smallCount > 0 {
                        HStack {
                            Image(systemName: "ellipsis.circle").foregroundStyle(.secondary).frame(width: 18)
                            Text("\(Int(node.smallCount).formatted()) smaller items").foregroundStyle(.secondary)
                            Spacer()
                            Text(model.bytes(node.smallBytes(logical: model.logicalSizes))).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .help("Items under the detail threshold (\(model.bytes(Int64(model.thresholdKB) * 1024))) are counted but not listed.")
                    }
                }
                .padding(.horizontal, 6)
            }
        }
    }
}

struct InfoCard: View {
    @Environment(AppModel.self) private var model
    let info: HoverInfo?
    let fallback: FileNode
    let folder: FileNode

    var body: some View {
        let n = info?.node ?? (info == nil ? fallback : nil)
        let size = info?.size ?? model.size(fallback)
        let parentSize = model.size(info?.parent ?? n?.parent ?? folder)
        let diskTotal = model.volume?.total ?? 0
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let n { NodeIcon(node: n).font(.title2) } else { Image(systemName: "ellipsis.circle").font(.title2).foregroundStyle(.secondary) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(n.map { $0.parent == nil ? model.scanRootName : $0.name } ?? info?.title ?? "")
                        .font(.headline).lineLimit(2).truncationMode(.middle)
                    Text(n?.kindName ?? "Below the detail threshold").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(model.bytes(size)).font(.system(size: 26, weight: .semibold)).monospacedDigit()
            Text(ByteFormat.exact(size)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                if parentSize > 0 && (n?.parent != nil || info != nil) {
                    row("Share of folder", pct(size, parentSize))
                }
                if diskTotal > 0 { row("Share of disk", pct(size, diskTotal)) }
                if let n {
                    if n.isDirectory {
                        row("Contains", "\(Int(n.fileCount).formatted()) files, \(Int(n.dirCount).formatted()) folders")
                    }
                    if model.logicalSizes == false && n.logicalSize != n.size {
                        row("File size", model.bytes(n.logicalSize))
                    }
                    row("Modified", n.modified.shortText)
                    if !n.isDirectory && !model.isPhone { row("Last opened", n.accessed.shortText) }
                    if n.lastUsed != .distantPast { row("Last used", n.lastUsed.shortText) }
                } else if let info {
                    row("Items", info.count.formatted())
                }
            }
            .font(.callout)
            if let n {
                if !model.isPhone { InsightText(path: n.path) }
                Text(n.path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
                    .textSelection(.enabled)
                HStack {
                    if model.isPhone {
                        if !n.isDirectory {
                            Button { model.quickLook(n) } label: { Image(systemName: "eye") }.help("Quick Look")
                        }
                        Button { model.copyFromPhone([n]) } label: { Image(systemName: "square.and.arrow.down") }.help("Copy to Mac")
                    } else {
                        Button { FileActions.reveal([n.url]) } label: { Image(systemName: "folder") }.help("Reveal in Finder")
                        Button { model.quickLook(n) } label: { Image(systemName: "eye") }.help("Quick Look")
                    }
                    Button { FileActions.copyPaths([n.url]) } label: { Image(systemName: "doc.on.clipboard") }.help("Copy path")
                    if n.isDirectory && !model.isPhone { Button { model.rescan(n) } label: { Image(systemName: "arrow.clockwise") }.help("Rescan") }
                    Spacer()
                    if n.parent != nil {
                        Button(role: .destructive) { model.requestTrash([n]) } label: { Label(model.isPhone ? "Delete…" : "Trash…", systemImage: "trash") }
                    }
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).monospacedDigit()
        }
    }

    private func pct(_ a: Int64, _ b: Int64) -> String {
        guard b > 0 else { return "—" }
        return String(format: "%.2f%%", Double(a) / Double(b) * 100)
    }
}

/// Explore's list mode: the current folder's children in a sortable table.
struct ChildrenTable: View {
    @Environment(AppModel.self) private var model
    let node: FileNode
    @State private var sortOrder = [KeyPathComparator(\FileNode.size, order: .reverse)]
    @State private var selection = Set<FileNode.ID>()

    var body: some View {
        let _ = model.revision
        let rows = node.children.sorted(using: sortOrder)
        let total = max(1, model.size(node))
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { n in
                HStack(spacing: 6) { NodeIcon(node: n).frame(width: 16); Text(n.name).lineLimit(1) }
            }
            .width(min: 180, ideal: 300)
            TableColumn("Size", value: model.logicalSizes ? \FileNode.logicalSize : \FileNode.size) { n in
                Text(model.sizeText(n)).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 70, ideal: 90)
            TableColumn("Share") { (n: FileNode) in
                HStack {
                    ShareBar(fraction: Double(model.size(n)) / Double(total), color: n.isFolder ? .blue.opacity(0.7) : n.category.color)
                    Text(String(format: "%.1f%%", Double(model.size(n)) / Double(total) * 100)).monospacedDigit()
                        .foregroundStyle(.secondary).frame(width: 46, alignment: .trailing)
                }
            }
            .width(min: 120, ideal: 160)
            TableColumn("Items", value: \.fileCount) { n in
                Text(n.isFolder ? Int(n.fileCount).formatted() : "—").monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 70)
            TableColumn("Kind", value: \.kindName) { n in Text(n.kindName).foregroundStyle(.secondary) }
                .width(min: 60, ideal: 100)
            TableColumn("Modified", value: \.modified) { n in Text(n.modified.shortText).foregroundStyle(.secondary) }
                .width(min: 80, ideal: 100)
        }
        .contextMenu(forSelectionType: FileNode.ID.self) { ids in
            NodeMenu(nodes: rows.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            guard let n = rows.first(where: { ids.contains($0.id) }) else { return }
            if n.isDirectory && !n.children.isEmpty { model.explore(n) } else { model.openFile(n) }
        }
        .onChange(of: selection) {
            let sel = rows.filter { selection.contains($0.id) }
            model.currentSelection = sel
            if let first = sel.first { model.exploreSelection = first }
        }
        .onChange(of: model.revision) { selection.formIntersection(node.children.map(\.id)) }
        .onKeyPress(.space) {
            guard let n = rows.first(where: { selection.contains($0.id) }) else { return .ignored }
            model.quickLook(model.quickLookURL == nil ? n : nil)
            return .handled
        }
    }
}
