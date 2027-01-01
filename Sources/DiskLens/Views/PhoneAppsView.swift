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
                       subtitle: model.isIPhone ? "Sizes come from the iPhone. Data is what each app stored, such as downloads and chats."
                           : "Sizes come from Android, which measures them about once a day. Data includes the cache and what apps keep in Android/data, which also counts as files in the scan.")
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
            TableColumn("Cache in Data", value: \.cacheSize) { a in size(a, a.cacheSize, isKnown: !model.isIPhone).foregroundStyle(.secondary) }.width(min: 70, ideal: 90)
            TableColumn("Package", value: \.id) { a in
                Text(a.id).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            .width(min: 140, ideal: 280)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: PhoneApp.ID.self) { ids in
            let apps = rows.filter { ids.contains($0.id) }
            Button(model.isIPhone ? "Copy Identifier" : "Copy Package Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(apps.map(\.id).joined(separator: "\n"), forType: .string)
            }
            Divider()
            Button("Uninstall…", role: .destructive) { model.requestUninstall(apps) }.disabled(apps.allSatisfy(\.isSystem))
        }
    }

    private func size(_ app: PhoneApp, _ bytes: Int64, isKnown: Bool = true) -> some View {
        Text(app.isMeasured && isKnown ? model.bytes(bytes) : "—").monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
            .help(!isKnown ? "An iPhone doesn't tell" : app.isMeasured ? ByteFormat.exact(bytes) : "Not measured yet")
    }

    private func statusBar(_ rows: [PhoneApp]) -> some View {
        let picked = rows.filter { selection.contains($0.id) }
        return HStack {
            Text("\(rows.count.formatted()) apps · \(model.bytes(rows.reduce(0) { $0 + $1.total }))")
            Spacer()
            if !picked.isEmpty {
                Text("\(picked.count) selected · \(model.bytes(picked.reduce(0) { $0 + $1.total }))")
                Button(role: .destructive) { model.requestUninstall(picked) } label: { Label("Uninstall…", systemImage: "trash") }
                    .labelStyle(.titleAndIcon).controlSize(.small).tint(.red)
                    .disabled(picked.allSatisfy(\.isSystem))
                    .help("Apps that came with the phone can't be uninstalled")
            }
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

/// Lists what is about to be uninstalled.
struct UninstallSheet: View {
    @Environment(AppModel.self) private var model
    let request: UninstallRequest

    var body: some View {
        let n = request.apps.count
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "trash.circle.fill").font(.system(size: 40)).foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Uninstall \(n) app\(n == 1 ? "" : "s") from \(request.phone.name)?").font(.title3.weight(.semibold))
                    Text("About \(model.bytes(request.total))").foregroundStyle(.secondary).monospacedDigit()
                }
            }
            List(request.apps) { a in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(a.name)
                        Text(a.id).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Text(a.isMeasured ? model.bytes(a.total) : "Not measured yet").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 120, maxHeight: 320)
            Label("This also deletes what the app\(n == 1 ? "" : "s") stored on the phone, such as chats, downloads and sign-ins. It can't be undone.", systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(.orange)
            if !request.phone.isIPhone {
                Text("Some names are guesses, so check the package name below each one.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.uninstallRequest = nil }.keyboardShortcut(.cancelAction)
                Button("Uninstall", role: .destructive) { model.uninstall(request) }.tint(.red)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
