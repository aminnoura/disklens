import SwiftUI
import Charts
import DiskLensCore

struct CapacitySegment: Identifiable {
    let id: String
    let title: String
    let bytes: Int64
    let color: Color
    var category: FileCategory? = nil
    var count: Int? = nil
    var note: String? = nil
}

struct OverviewView: View {
    @Environment(AppModel.self) private var model
    let result: ScanResult
    @State private var hoveredSegment: String?
    @State private var angleSelection: Double?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if model.fromCache && model.followState == .off && !model.isScanning { cacheBanner }
                if model.isPartial && !model.isFillingIn { partialBanner }
                capacitySection
                HStack(alignment: .top, spacing: 20) {
                    donutSection.frame(maxWidth: 380)
                    preciseTable
                }
                statsRow
                HStack(alignment: .top, spacing: 20) {
                    largestFilesCard
                    hotspotsCard
                }
                if result.stats.inaccessibleCount > 0 { inaccessibleSection }
            }
            .padding(24)
        }
    }

    // MARK: Data

    private var volume: VolumeInfo? { model.volume }

    /// Allocated bytes are used here so the parts add up to the disk exactly.
    private var segments: [CapacitySegment] {
        var out: [CapacitySegment] = []
        var scanned: Int64 = 0
        for c in FileCategory.allCases {
            let a = result.stats.category(c)
            guard a.size > 0 else { continue }
            scanned += a.size
            out.append(CapacitySegment(id: "c\(c.rawValue)", title: c.title, bytes: a.size, color: c.color, category: c, count: a.count))
        }
        out.sort { $0.bytes > $1.bytes }
        guard let v = volume else { return out }
        var rest = max(0, v.used - scanned)
        if model.isPhone {
            out.append(CapacitySegment(id: "unaccounted", title: "Apps, app data and system", bytes: rest, color: Palette.unaccounted,
                                       note: model.isIPhone ? "An iPhone only shows its photos and videos to other programs. Apps in the sidebar shows how much each app uses."
                                           : "Android doesn't let other programs list the files inside apps. Apps in the sidebar shows how much each one uses. This also covers Secure Folder and other users of the phone."))
        } else if model.scanIsWholeVolume {
            // Volumes that share the disk but aren't part of the scan (Preboot, Recovery, VM swap…), measured by diskutil.
            let others = model.containerVolumes.filter { !$0.isScanned }
            let otherBytes = min(rest, others.reduce(Int64(0)) { $0 + $1.consumed })
            if otherBytes > 0 {
                out.append(CapacitySegment(id: "volumes", title: result.rootPath == "/" ? "Preboot, Recovery & VM volumes" : "Other volumes on this disk", bytes: otherBytes, color: Color(hex: 0x484A55),
                                           note: others.map { "\($0.name): \(model.bytes($0.consumed))" }.joined(separator: "\n")))
                rest -= otherBytes
            }
            out.append(CapacitySegment(id: "unaccounted", title: model.isPartial ? "Not scanned yet" : model.hasFullDiskAccess ? "Hidden system data" : "Protected or unreadable data",
                                       bytes: rest, color: Palette.unaccounted,
                                       note: model.isPartial ? "The scan hasn't reached this data." : "Data macOS didn't let DiskLens read: \(result.stats.inaccessibleCount.formatted()) folders such as Photos, Mail, Messages and other apps' containers, plus Spotlight indexes, snapshots and system-only folders. Grant Full Disk Access and rescan to measure most of it."))
        } else {
            out.append(CapacitySegment(id: "rest", title: "Rest of the disk (not in this folder)", bytes: rest, color: Palette.unaccounted))
        }
        if v.purgeable > 0 {
            out.append(CapacitySegment(id: "purgeable", title: "Purgeable", bytes: v.purgeable, color: Palette.purgeable,
                                       note: "Space macOS frees automatically when needed (cached iCloud files, snapshots)."))
        }
        out.append(CapacitySegment(id: "free", title: "Free", bytes: v.free, color: Palette.free))
        return out
    }

    // MARK: Sections

    private var cacheBanner: some View {
        HStack {
            Image(systemName: "clock.arrow.circlepath")
            Text("These are saved results from \(result.date.formatted(date: .abbreviated, time: .shortened)). DiskLens can't tell what changed since then, so it needs one full scan. You can keep using the app meanwhile.")
            Spacer()
            Button("Rescan Now") { model.startScan(root: result.rootPath) }
        }
        .padding(10)
        .background(Color.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }

    private var partialBanner: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle")
            Text("This scan was stopped early, so totals are too low. Folders marked ≥ weren't fully read; use Rescan on one to finish it. Partial results aren't saved.")
            Spacer()
            Button("Scan Again") { model.startScan(root: result.rootPath) }
        }
        .padding(10)
        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }

    private var capacitySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(volume?.name ?? model.scanRootName).font(.title.weight(.semibold))
                    Text([volume?.format, result.rootPath == "/" ? nil : "Scanned folder: \(result.root.path)"].compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let v = volume {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(model.bytes(v.free)) free of \(model.bytes(v.total))").font(.title3.weight(.medium)).monospacedDigit()
                        if !model.isPhone { Text("\(model.bytes(v.free + v.purgeable)) available including purgeable").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            capacityBar.frame(height: 34)
            legend
        }
    }

    private var capacityBar: some View {
        GeometryReader { g in
            let total = Double(max(1, volume?.total ?? segments.reduce(0) { $0 + $1.bytes }))
            HStack(spacing: 1) {
                ForEach(segments) { s in
                    let w = g.size.width * Double(s.bytes) / total
                    if w >= 0.5 {
                        Rectangle()
                            .fill(s.color.opacity(hoveredSegment == nil || hoveredSegment == s.id ? 1 : 0.45))
                            .frame(width: max(1, w - 1))
                            .overlay {
                                if w > 70 {
                                    Text(s.title).font(.caption2.weight(.medium)).foregroundStyle(.white).lineLimit(1).padding(.horizontal, 4)
                                        .shadow(radius: 1)
                                }
                            }
                            .onHover { hoveredSegment = $0 ? s.id : nil }
                            .onTapGesture { if let c = s.category { model.showCategory(c) } }
                            .help("\(s.title)\n\(model.bytes(s.bytes)) — \(ByteFormat.exact(s.bytes))\n\(percent(s.bytes, of: volume?.total ?? 0)) of disk\(s.category != nil ? "\nClick to see these files" : "")")
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
    }

    private var legend: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(segments) { s in
                Button {
                    if let c = s.category { model.showCategory(c) }
                } label: {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 3).fill(s.color).frame(width: 12, height: 12)
                        Text(s.title).lineLimit(1)
                        Text(model.bytes(s.bytes)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoveredSegment = $0 ? s.id : nil }
            }
        }
    }

    private var donutData: [(FileCategory, Double)] {
        FileCategory.allCases.map { ($0, Double(model.categoryTotal($0))) }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
    }

    private var donutSection: some View {
        let data = donutData
        let total = data.reduce(0) { $0 + $1.1 }
        let selected = selectedCategory(data)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Scanned space by category").font(.headline)
            Chart(data, id: \.0) { item in
                SectorMark(angle: .value("Size", item.1), innerRadius: .ratio(0.62), angularInset: 1)
                    .foregroundStyle(item.0.color)
                    .opacity(selected == nil || selected == item.0 ? 1 : 0.4)
                    .cornerRadius(3)
            }
            .chartAngleSelection(value: $angleSelection)
            .chartLegend(.hidden)
            .frame(height: 300)
            .chartBackground { _ in
                VStack(spacing: 2) {
                    if let c = selected {
                        Image(systemName: c.symbol).foregroundStyle(c.color)
                        Text(c.title).font(.headline)
                        Text(model.bytes(model.categoryTotal(c))).font(.title3.weight(.semibold)).monospacedDigit()
                        Text("Click to open").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Scanned").font(.caption).foregroundStyle(.secondary)
                        Text(model.bytes(Int64(total))).font(.title2.weight(.semibold)).monospacedDigit()
                        Text("\(result.stats.fileCount.formatted()) files").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .onTapGesture { if let c = selected { model.showCategory(c) } }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    private func selectedCategory(_ data: [(FileCategory, Double)]) -> FileCategory? {
        guard let a = angleSelection else { return nil }
        var acc = 0.0
        for (c, v) in data {
            acc += v
            if a <= acc { return c }
        }
        return nil
    }

    private var preciseTable: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Exact breakdown").font(.headline)
            Text("Sizes are space on disk, in \(model.unitsLabel).").font(.caption).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text("").gridColumnAlignment(.leading)
                    Text("Size").gridColumnAlignment(.trailing)
                    Text("Bytes").gridColumnAlignment(.trailing)
                    Text("Share").gridColumnAlignment(.trailing)
                    Text("Files").gridColumnAlignment(.trailing)
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Divider().gridCellColumns(5)
                if let v = volume {
                    summaryRow("Disk capacity", v.total, v.total, bold: true)
                    summaryRow("Used", v.used, v.total)
                    Divider().gridCellColumns(5)
                }
                ForEach(segments) { s in
                    GridRow {
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 2).fill(s.color).frame(width: 10, height: 10)
                            Text(s.title).lineLimit(1)
                            if let note = s.note {
                                Image(systemName: "info.circle").foregroundStyle(.secondary).help(note)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { if let c = s.category { model.showCategory(c) } }
                        Text(model.bytes(s.bytes)).monospacedDigit()
                        Text(s.bytes.formatted()).monospacedDigit().foregroundStyle(.secondary).font(.caption)
                        Text(percent(s.bytes, of: volume?.total ?? result.root.size)).monospacedDigit().foregroundStyle(.secondary)
                        Text(s.count.map { $0.formatted() } ?? "").monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
                Divider().gridCellColumns(5)
                summaryRow("Scanned total (\(result.root.path))", result.root.size, volume?.total ?? result.root.size, bold: true)
                if model.logicalSizes || result.root.logicalSize != result.root.size {
                    summaryRow("Scanned, by file size", result.root.logicalSize, volume?.total ?? result.root.size)
                }
            }
            if let v = volume, model.scanIsWholeVolume, !model.isPhone, result.root.size > v.used {
                Text("The scan measured more than “used” because APFS clones and shared blocks are counted once per file.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    private func summaryRow(_ title: String, _ bytes: Int64, _ total: Int64, bold: Bool = false) -> some View {
        GridRow {
            Text(title).fontWeight(bold ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
            Text(model.bytes(bytes)).monospacedDigit().fontWeight(bold ? .semibold : .regular)
            Text(bytes.formatted()).monospacedDigit().foregroundStyle(.secondary).font(.caption)
            Text(percent(bytes, of: total)).monospacedDigit().foregroundStyle(.secondary)
            Text("")
        }
        .font(.callout)
    }

    private func percent(_ part: Int64, of total: Int64) -> String {
        guard total > 0 else { return "—" }
        let p = Double(part) / Double(total) * 100
        return p < 0.01 && part > 0 ? "<0.01%" : String(format: "%.2f%%", p)
    }

    private var statsRow: some View {
        HStack(spacing: 12) {
            StatTile(title: "Files", value: result.stats.fileCount.formatted(), symbol: "doc")
            StatTile(title: "Folders", value: result.stats.dirCount.formatted(), symbol: "folder")
            StatTile(title: "Scanned", value: model.bytes(result.root.size), detail: ByteFormat.exact(result.root.size), symbol: "internaldrive")
            StatTile(title: "Scan time", value: Duration.seconds(result.duration).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated)),
                     detail: result.date.formatted(date: .abbreviated, time: .shortened), symbol: "timer")
            StatTile(title: "Unreadable folders", value: result.stats.inaccessibleCount.formatted(),
                     detail: model.isPhone ? "Protected by \(model.isIPhone ? "iOS" : "Android")" : model.hasFullDiskAccess ? "Protected by macOS" : "Grant Full Disk Access", symbol: "lock")
        }
    }

    private var largestFilesCard: some View {
        // The index is sorted by allocated size; re-rank the head for logical sizes.
        let files = Array((model.index?.items ?? []).prefix(300).sorted { model.size($0) > model.size($1) }.prefix(10))
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Largest files").font(.headline)
                Spacer()
                Button("Show All") { model.sidebar = .largestFiles }.buttonStyle(.link)
            }
            ForEach(files) { n in
                NodeRow(node: n, total: files.first.map { model.size($0) } ?? 1) { model.explore(n) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    /// Folders where space concentrates: none of their subfolders holds most of their size.
    private var hotspots: [FileNode] {
        guard let folders = model.index?.folders else { return [] }
        var picked: [FileNode] = []
        let minSize = result.root.size / 200
        for f in folders where f.size >= minSize {
            let biggestChild = f.children.filter(\.isFolder).map(\.size).max() ?? 0
            guard Double(biggestChild) < Double(f.size) * 0.5 else { continue }
            if picked.contains(where: { f.isDescendant(of: $0) || $0.isDescendant(of: f) }) { continue }
            picked.append(f)
            if picked.count == 10 { break }
        }
        return picked
    }

    private var hotspotsCard: some View {
        let spots = hotspots
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Where space concentrates").font(.headline)
                Spacer()
                Button("Largest Folders") { model.sidebar = .largestFolders }.buttonStyle(.link)
            }
            ForEach(spots) { n in
                NodeRow(node: n, total: spots.first.map { model.size($0) } ?? 1, showPath: true) { model.explore(n) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    private var inaccessibleSection: some View {
        DisclosureGroup("\(result.stats.inaccessibleCount.formatted()) folders couldn't be read") {
            VStack(alignment: .leading, spacing: 4) {
                if !model.hasFullDiskAccess && !model.isPhone {
                    Button("Grant Full Disk Access…") { Permissions.openFullDiskAccessSettings() }
                }
                ForEach(result.stats.inaccessible.prefix(60), id: \.self) { p in
                    Text(p).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Compact clickable row with icon, name, bar and size.
struct NodeRow: View {
    @Environment(AppModel.self) private var model
    let node: FileNode
    let total: Int64
    var showPath = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                NodeIcon(node: node).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.name).lineLimit(1).truncationMode(.middle)
                    if showPath {
                        Text(node.parentPath).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    }
                    ShareBar(fraction: Double(model.size(node)) / Double(max(1, total)), color: node.isFolder ? .blue.opacity(0.7) : node.category.color)
                }
                Text(model.sizeText(node)).monospacedDigit().foregroundStyle(.secondary).frame(width: 84, alignment: .trailing)
            }
            .padding(.vertical, 3).padding(.horizontal, 6)
            .background(hover ? Color.accentColor.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(node.path)
        .contextMenu { NodeMenu(nodes: [node]) }
    }
}
