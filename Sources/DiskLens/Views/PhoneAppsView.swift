import SwiftUI
import DiskLensCore

/// Apps on the phone, by size.
struct PhoneAppsView: View {
    @Environment(AppModel.self) private var model
    @State private var sortOrder = [KeyPathComparator(\PhoneApp.total, order: .reverse)]
    @State private var selection = Set<PhoneApp.ID>()
    @State private var search = ""
    @State private var includeSystem = false

    var body: some View {
        let rows = computeRows()
        VStack(spacing: 0) {
            PageHeader(title: "Apps", symbol: "app.badge",
                       subtitle: "Sizes come from Android, which measures them about once a day. Data includes the cache and what apps keep in Android/data, which also counts as files in the scan.")
            HStack(spacing: 12) {
                Toggle("Include system apps", isOn: $includeSystem)
                Spacer()
                if model.isLoadingPhoneApps { ProgressView().controlSize(.mini) }
                Button("Refresh") { Task { await model.loadPhoneApps() } }.disabled(model.isLoadingPhoneApps)
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.bottom, 8)
            Divider()
            table(rows)
                .overlay {
                    if rows.isEmpty {
                        if let problem = model.phoneAppsProblem {
                            ContentUnavailableView("App Sizes Aren't Available", systemImage: "app.dashed", description: Text(problem))
                        } else if model.isLoadingPhoneApps {
                            ProgressView("Asking the phone…")
                        } else {
                            ContentUnavailableView("No Matching Apps", systemImage: "app.dashed")
                        }
                    }
                }
            Divider()
            statusBar(rows)
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Filter apps")
        // Also when the phone is connected again.
        .task(id: "\(model.scanRoot) \(model.phone(for: model.scanRoot) != nil)") { await model.loadPhoneApps() }
    }

    private func table(_ rows: [PhoneApp]) -> some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { a in
                HStack(spacing: 6) {
                    Image(systemName: a.isSystem ? "gearshape" : "app").foregroundStyle(.secondary).frame(width: 16)
                    Text(a.name).lineLimit(1)
                    if !a.isMeasured { Pill(text: "Not measured yet") }
                    if a.isDisabled { Pill(text: "Disabled") }
                }
            }
            .width(min: 140, ideal: 200)
            TableColumn("Total", value: \.total) { a in size(a, a.total).fontWeight(.medium) }.width(min: 70, ideal: 90)
            TableColumn("App", value: \.appSize) { a in size(a, a.appSize).foregroundStyle(.secondary) }.width(min: 70, ideal: 90)
            TableColumn("Data", value: \.dataSize) { a in size(a, a.dataSize).foregroundStyle(.secondary) }.width(min: 70, ideal: 90)
            TableColumn("Cache in Data", value: \.cacheSize) { a in size(a, a.cacheSize).foregroundStyle(.secondary) }.width(min: 70, ideal: 90)
            TableColumn("Package", value: \.id) { a in
                Text(a.id).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            .width(min: 140, ideal: 280)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
    }

    private func size(_ app: PhoneApp, _ bytes: Int64) -> some View {
        Text(app.isMeasured ? model.bytes(bytes) : "—").monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
            .help(app.isMeasured ? ByteFormat.exact(bytes) : "Installed since Android last measured its apps")
    }

    private func statusBar(_ rows: [PhoneApp]) -> some View {
        let picked = rows.filter { selection.contains($0.id) }
        return HStack {
            Text("\(rows.count.formatted()) apps · \(model.bytes(rows.reduce(0) { $0 + $1.total }))")
            Spacer()
            if !picked.isEmpty { Text("\(picked.count) selected · \(model.bytes(picked.reduce(0) { $0 + $1.total }))") }
        }
        .font(.callout).monospacedDigit()
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func computeRows() -> [PhoneApp] {
        model.phoneApps.filter { a in
            (includeSystem || !a.isSystem)
                && (search.isEmpty || a.name.localizedCaseInsensitiveContains(search) || a.id.localizedCaseInsensitiveContains(search))
        }
        .sorted(using: sortOrder)
    }
}
