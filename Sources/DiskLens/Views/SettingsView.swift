import SwiftUI
import DiskLensCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gearshape") }
            scanning.tabItem { Label("Scanning", systemImage: "magnifyingglass") }
            thresholds.tabItem { Label("Thresholds", systemImage: "slider.horizontal.3") }
            exclusions.tabItem { Label("Exclusions", systemImage: "nosign") }
            permissions.tabItem { Label("Permissions", systemImage: "lock.shield") }
        }
        .frame(width: 560, height: 380)
    }

    private var general: some View {
        @Bindable var model = model
        return Form {
            Picker("Units", selection: $model.binaryUnits) {
                Text("Decimal — 1 GB = 1,000,000,000 bytes (like Finder)").tag(false)
                Text("Binary — 1 GiB = 1,073,741,824 bytes").tag(true)
            }
            Picker("Measure", selection: $model.logicalSizes) {
                Text("Space on disk (allocated blocks)").tag(false)
                Text("File size (logical bytes)").tag(true)
            }
            Picker("Appearance", selection: $model.appearance) {
                Text("System").tag(0)
                Text("Light").tag(1)
                Text("Dark").tag(2)
            }
            Stepper("Rows shown in lists: \(model.maxRows.formatted())", value: $model.maxRows, in: 500...100_000, step: 500)
        }
        .formStyle(.grouped)
    }

    private var scanning: some View {
        @Bindable var model = model
        return Form {
            Picker("Scan on launch", selection: $model.defaultRoot) {
                Text("Entire startup disk").tag("/")
                Text("Home folder").tag(NSHomeDirectory())
                if model.defaultRoot != "/" && model.defaultRoot != NSHomeDirectory() {
                    Text(model.defaultRoot).tag(model.defaultRoot)
                }
            }
            Button("Choose Another Folder…") {
                if let p = FileActions.chooseFolder(message: "Folder to load by default") { model.defaultRoot = p }
            }
            Picker("List files of at least", selection: $model.thresholdKB) {
                Text("Every file").tag(0)
                Text("64 KB").tag(64)
                Text("256 KB").tag(256)
                Text("512 KB").tag(512)
                Text("1 MB").tag(1024)
                Text("10 MB").tag(10_240)
            }
            Text("Smaller files are still measured and counted in every total, but aren't listed individually. Lower values use more memory on large disks. Applies to the next scan.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    private var thresholds: some View {
        @Bindable var model = model
        return Form {
            Stepper("“Large” files start at \(model.largeFileMB) MB", value: $model.largeFileMB, in: 1...100_000, step: 50)
            Stepper("“Old” means unused for \(model.oldDays) days", value: $model.oldDays, in: 7...3650, step: 30)
            Stepper("Old downloads: older than \(model.downloadsDays) days", value: $model.downloadsDays, in: 1...3650, step: 15)
            Stepper("Duplicates: files of at least \(model.duplicateMinMB) MB", value: $model.duplicateMinMB, in: 1...100_000)
        }
        .formStyle(.grouped)
    }

    private var exclusions: some View {
        @Bindable var model = model
        return Form {
            Section {
                TextEditor(text: $model.exclusionsText)
                    .font(.body.monospaced())
                    .frame(minHeight: 160)
                Button("Add Folder…") {
                    if let p = FileActions.chooseFolder(message: "Folder to exclude from suggestions") {
                        model.exclusionsText += (model.exclusionsText.isEmpty || model.exclusionsText.hasSuffix("\n") ? "" : "\n") + p
                    }
                }
            } header: {
                Text("Never suggest removing anything inside these folders (one path per line)")
            } footer: {
                Text("System folders (/System, /usr, your Library root…) are always protected.").font(.caption)
            }
        }
        .formStyle(.grouped)
    }

    private var permissions: some View {
        Form {
            LabeledContent("Full Disk Access") {
                Label(model.hasFullDiskAccess ? "Granted" : "Not granted",
                      systemImage: model.hasFullDiskAccess ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(model.hasFullDiskAccess ? .green : .orange)
            }
            Text("Without Full Disk Access, macOS hides some folders (Mail, Messages, Safari, other apps' containers). Their space still shows up, as “System & unreadable”. After granting access, quit and reopen DiskLens.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Open Privacy & Security Settings") { Permissions.openFullDiskAccessSettings() }
            Button("Check Again") { model.hasFullDiskAccess = Permissions.hasFullDiskAccess() }
        }
        .formStyle(.grouped)
    }
}
