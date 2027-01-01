import SwiftUI
import DiskLensCore

struct BreakdownRow: Identifiable {
    let id: String
    let label: String
    let size: Int64
    let count: Int
    let active: Bool
    let action: () -> Void
}

/// One clickable bar list (by type, location or age).
struct BreakdownPanel: View {
    @Environment(AppModel.self) private var model
    let title: String
    let symbol: String
    let rows: [BreakdownRow]
    var footnote: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
            ScrollView {
                VStack(spacing: 3) {
                    let top = max(1, rows.map(\.size).max() ?? 1)
                    ForEach(rows) { r in
                        Button(action: r.action) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(r.label).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(model.bytes(r.size)).monospacedDigit()
                                    Text(r.count.formatted()).monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
                                }
                                ShareBar(fraction: Double(r.size) / Double(top), color: r.active ? .accentColor : .secondary.opacity(0.6))
                            }
                            .font(.caption)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(r.active ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(r.active ? "Click to remove this filter" : "Click to show only these files")
                    }
                }
            }
            if let footnote { Text(footnote).font(.caption2).foregroundStyle(.tertiary) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct CategoryView: View {
    @Environment(AppModel.self) private var model
    let category: FileCategory
    @State private var showBreakdown = true
    @State private var locations: [(node: FileNode, size: Int64, count: Int)] = []

    private var filter: Binding<FileFilter> {
        Binding(get: { model.categoryFilters[category] ?? FileFilter() },
                set: { model.categoryFilters[category] = $0 })
    }

    private var items: [FileNode] { model.index?.byCategory[category] ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            header
            if showBreakdown {
                HStack(alignment: .top, spacing: 10) {
                    typePanel
                    locationPanel
                    agePanel
                }
                .frame(height: 220)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
            Divider()
            FileListView(title: category.title, source: items, sourceKey: "cat\(category.rawValue)", filter: filter,
                         extensionOptions: extOptions, showsLastUsed: category == .apps)
        }
        .task(id: model.revision) { await computeLocations() }
    }

    private var stats: Agg { model.result?.stats.category(category) ?? Agg() }

    private var header: some View {
        let listed = items.count
        let listedBytes = items.reduce(Int64(0)) { $0 + model.size($1) }
        let total = model.bytes(stats)
        return HStack(alignment: .center, spacing: 14) {
            Image(systemName: category.symbol).font(.system(size: 30)).foregroundStyle(category.color)
                .frame(width: 44, height: 44)
                .background(category.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text(category.title).font(.title2.weight(.semibold))
                Text("\(model.bytes(total)) in \(stats.count.formatted()) items · \(ByteFormat.exact(total))")
                    .monospacedDigit().foregroundStyle(.secondary)
                if stats.count > listed {
                    Text("\(listed.formatted()) items of \(model.bytes(Int64(model.thresholdKB) * 1024)) or more are listed (\(model.bytes(listedBytes))). The other \((stats.count - listed).formatted()) small files (\(model.bytes(max(0, total - listedBytes)))) are counted in every total.")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Toggle(isOn: $showBreakdown.animation()) { Label("Breakdown", systemImage: "chart.bar.xaxis") }
                .toggleStyle(.button)
        }
        .padding(12)
    }

    private var extOptions: [ExtOption] {
        (model.result?.stats.extensions(category) ?? [:])
            .map { ExtOption(ext: $0.key, size: model.bytes($0.value), count: $0.value.count) }
            .sorted { $0.size > $1.size }
    }

    private var typePanel: some View {
        let f = filter.wrappedValue
        let rows = extOptions.prefix(14).map { o in
            BreakdownRow(id: o.ext, label: o.ext.isEmpty ? "(no extension)" : "." + o.ext, size: o.size, count: o.count,
                         active: f.extensions.contains(o.ext)) {
                var nf = filter.wrappedValue
                if nf.extensions == [o.ext] { nf.extensions = [] } else { nf.extensions = [o.ext] }
                filter.wrappedValue = nf
            }
        }
        return BreakdownPanel(title: "By type", symbol: "doc.on.doc", rows: Array(rows), footnote: "Exact, includes small files")
    }

    private var locationPanel: some View {
        let f = filter.wrappedValue
        let rows = locations.prefix(14).map { l in
            BreakdownRow(id: "\(ObjectIdentifier(l.node).hashValue)", label: l.node.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"),
                         size: l.size, count: l.count, active: f.location === l.node) {
                var nf = filter.wrappedValue
                nf.location = nf.location === l.node ? nil : l.node
                filter.wrappedValue = nf
            }
        }
        return BreakdownPanel(title: "By location", symbol: "folder", rows: Array(rows), footnote: "Folders holding the listed files")
    }

    private var agePanel: some View {
        let f = filter.wrappedValue
        let ages = model.result?.stats.ages(category) ?? []
        let rows = ages.enumerated().map { i, a in
            BreakdownRow(id: "age\(i)", label: Categorizer.ageBucketTitles[i], size: model.bytes(a), count: a.count, active: f.ageBucket == i) {
                var nf = filter.wrappedValue
                nf.ageBucket = nf.ageBucket == i ? nil : i
                filter.wrappedValue = nf
            }
        }
        return BreakdownPanel(title: "By last modified", symbol: "calendar", rows: rows, footnote: "Exact, includes small files")
    }

    private func computeLocations() async {
        let src = items
        let logical = model.logicalSizes
        let out = await model.readTree { () -> [(node: FileNode, size: Int64, count: Int)] in
            var d: [ObjectIdentifier: (FileNode, Int64, Int)] = [:]
            for n in src {
                // Group by the folder holding the item (packages group by their own parent).
                guard let p = n.parent else { continue }
                let k = ObjectIdentifier(p)
                if let e = d[k] { d[k] = (p, e.1 + n.size(logical: logical), e.2 + 1) } else { d[k] = (p, n.size(logical: logical), 1) }
            }
            return d.values.map { (node: $0.0, size: $0.1, count: $0.2) }.sorted { $0.size > $1.size }.prefix(30).map { $0 }
        }
        locations = out
    }
}

// MARK: - Largest files / old & large

struct LargestFilesView: View {
    @Environment(AppModel.self) private var model
    @State private var filter = FileFilter()

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Largest Files", symbol: "doc.badge.arrow.up",
                       subtitle: "Every file and app on the scanned disk, biggest first. Sort\(model.isPhone ? " or filter to find what you need." : ", filter, and select several to trash them at once.")")
            FileListView(title: "Largest Files", source: model.index?.items ?? [], sourceKey: "all", filter: $filter)
        }
    }
}

struct OldLargeView: View {
    @Environment(AppModel.self) private var model
    @State private var filter = FileFilter()
    @State private var initialized = false

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Old & Large", symbol: "clock.badge.exclamationmark",
                       subtitle: "Files of at least \(model.bytes(Int64(model.largeFileMB) * 1_000_000)) that you haven't \(model.isPhone ? "" : "opened or ")changed in \(FileFilter.daysText(model.oldDays)). Change the defaults in Settings.")
            FileListView(title: "Old and Large Files", source: model.index?.items ?? [], sourceKey: "oldlarge", filter: $filter)
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true
            filter.minSize = Int64(model.largeFileMB) * 1_000_000
            filter.notUsedForDays = model.oldDays
        }
    }
}

struct PageHeader: View {
    let title: String
    let symbol: String
    let subtitle: String
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title).foregroundStyle(.tint).frame(width: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.weight(.semibold))
                Text(subtitle).foregroundStyle(.secondary).font(.callout)
            }
            Spacer()
        }
        .padding(12)
    }
}
