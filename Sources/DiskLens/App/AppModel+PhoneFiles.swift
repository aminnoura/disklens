import SwiftUI
import DiskLensCore

/// A copy or deletion on a phone that is under way.
@Observable @MainActor
final class PhoneJob {
    let title: String
    let token = ScanProgress()
    var detail = ""
    /// Nil while it can't be measured.
    var fraction: Double?
    var isStopping = false
    init(_ title: String) { self.title = title }
    func stop() { isStopping = true; token.cancel() }
}

/// Asks for the name of a new folder, or a new name for an item.
struct NamePrompt: Identifiable {
    enum Kind { case rename, newFolder }
    let id = UUID()
    let kind: Kind
    let path: String
    let phone: PhoneStorage
}

/// Apps waiting for the user to confirm that they should go.
struct UninstallRequest: Identifiable {
    let id = UUID()
    let apps: [PhoneApp]
    let phone: PhoneStorage
    var total: Int64 { apps.reduce(0) { $0 + $1.total } }
}

/// Changing files on a phone.
extension AppModel {
    /// The phone on screen, if it can be reached and isn't busy.
    private func phoneForChanges() -> PhoneStorage? {
        guard isPhone else { return nil }
        if phoneJob != nil { toast = Toast(text: "Wait until the current phone task is finished, or stop it."); return nil }
        guard let p = phone(for: scanRoot) else {
            notice = "\(phoneName(scanRoot)) isn't connected. Connect it with a cable and unlock it."
            return nil
        }
        return p
    }

    private func plural(_ n: Int) -> String { "\(n) item\(n == 1 ? "" : "s")" }

    // MARK: Requests

    func requestPhoneDelete(_ items: [TrashItem]) {
        guard let phone = phoneForChanges() else { return }
        let blocked = items.filter { PhoneFiles.isProtected($0.path, in: phone) }
        let allowed = FileActions.outermost(items.filter { !PhoneFiles.isProtected($0.path, in: phone) })
        if phone.isIPhone {
            guard !allowed.isEmpty else { notice = "Open this folder and choose what to delete in it."; return }
            guard let all = iPhoneItemsToDelete(allowed, on: phone) else { return }
            trashRequest = TrashRequest(items: all, permanentOnly: true, phone: phone, addedParts: all.count - allowed.count)
            return
        }
        if !blocked.isEmpty {
            notice = "These folders belong to Android and can't be removed. You can delete what's inside them.\n" + blocked.prefix(6).map(\.path).joined(separator: "\n")
        }
        if !allowed.isEmpty { trashRequest = TrashRequest(items: allowed, permanentOnly: true, phone: phone) }
    }

    func askForName(_ kind: NamePrompt.Kind, at node: FileNode) {
        guard !isIPhone, isInTree(node), let phone = phoneForChanges() else { return }
        if kind == .rename, PhoneFiles.isProtected(node.path, in: phone) {
            notice = "“\(node.name)” belongs to Android and can't be renamed."
            return
        }
        nameText = kind == .rename ? node.name : "New Folder"
        namePrompt = NamePrompt(kind: kind, path: node.path, phone: phone)
    }

    func applyName(_ prompt: NamePrompt) {
        let name = nameText
        namePrompt = nil
        if prompt.kind == .rename, name == (prompt.path as NSString).lastPathComponent { return }
        runPhoneJob(prompt.kind == .rename ? "Renaming" : "Creating folder", on: prompt.phone) { store, _ in
            let files = try Self.androidFiles(store)
            switch prompt.kind {
            case .rename: try files.rename(prompt.path, to: name)
            case .newFolder: try files.makeFolder(name, in: prompt.path)
            }
            return prompt.kind == .rename ? "Renamed to “\(name)”" : "Created “\(name)”"
        }
    }

    // MARK: Copying

    func copyFromPhone(_ nodes: [FileNode]) {
        guard let phone = phoneForChanges() else { return }
        let items = FileActions.outermost(nodes.filter(isInTree).map(TrashItem.init(node:)))
        guard !items.isEmpty, let folder = FileActions.chooseFolder(message: "Choose where to copy \(plural(items.count)) from \(phone.name)") else { return }
        copyFromPhone(items, phone: phone, to: folder, thenDelete: false)
    }

    /// Copies, compares each copy with the original, and only then deletes the original.
    func moveFromPhone(_ request: TrashRequest) {
        guard let phone = request.phone,
              let folder = FileActions.chooseFolder(message: "Choose where to copy \(plural(request.items.count)) before deleting from \(phone.name)") else { return }
        trashRequest = nil
        copyFromPhone(request.items, phone: phone, to: folder, thenDelete: true)
    }

    private func copyFromPhone(_ items: [TrashItem], phone: PhoneStorage, to folder: String, thenDelete: Bool) {
        let target = URL(fileURLWithPath: folder)
        let total = items.reduce(Int64(0)) { $0 + ($1.node?.logicalSize ?? $1.size) }
        if let v = VolumeInfo(url: target), v.total > 0, max(v.available, v.availableImportant) < total + 100_000_000 {
            notice = "There isn't enough space on \(v.name). The copy needs \(bytes(total))."
            return
        }
        let paths = items.map { (path: $0.path, size: $0.node?.logicalSize ?? $0.size) }
        runPhoneJob(thenDelete ? "Moving to Mac" : "Copying to Mac", on: phone, changesPhone: thenDelete) { files, job in
            var outcomes: [PhoneFiles.Outcome] = []
            var copied = 0
            var before: Int64 = 0
            var copies: [(path: String, copy: URL)] = []
            for (i, item) in paths.enumerated() {
                let label = "\(i + 1) of \(paths.count): \((item.path as NSString).lastPathComponent)"
                if job.token.isCancelled { outcomes.append(.init(path: item.path, error: "Stopped.")); continue }
                do {
                    let done = before
                    let meter = CopyMeter()
                    defer { meter.stop() }
                    let copy = try files.copyToMac(item.path, into: target, isStopped: { job.token.isCancelled }) { part in
                        meter.start(part) { now in
                            Task { @MainActor in
                                job.detail = label
                                if total > 0 { job.fraction = min(1, Double(done + now) / Double(total)) }
                            }
                        }
                    }
                    meter.stop()
                    copied += 1
                    if thenDelete, files is IPhoneFiles {
                        copies.append((item.path, copy))
                    } else if thenDelete {
                        let files = try Self.androidFiles(files)
                        Task { @MainActor in job.detail = "Comparing " + label }
                        outcomes.append(try files.deleteCopied(item.path, copy: copy, isStopped: { job.token.isCancelled }))
                    }
                } catch { outcomes.append(.init(path: item.path, error: error.localizedDescription)) }
                before += item.size
            }
            // Deleting one part of a photo can remove the others, so everything is copied first.
            if thenDelete, let iPhone = files as? IPhoneFiles {
                outcomes += iPhone.deleteCopied(copies, isStopped: { job.token.isCancelled }) { n in
                    Task { @MainActor in job.detail = "Comparing and deleting"; job.fraction = Double(n) / Double(paths.count) }
                }
            }
            return PhoneResult(outcomes: outcomes, message: "Copied \(copied) item\(copied == 1 ? "" : "s")"
                               + (thenDelete ? " and deleted \(outcomes.filter { $0.error == nil }.count) from the phone" : ""))
        } finished: { [weak self] in
            self?.toast = Toast(text: $0.message)
            if $0.outcomes.allSatisfy({ $0.error == nil }) { FileActions.reveal([target]) }
        }
    }

    func copyToPhone(into node: FileNode) {
        guard !isIPhone, isInTree(node), node.isDirectory, let phone = phoneForChanges() else { return }
        let folder = node.path
        let sources = FileActions.chooseItems(message: "Choose files or folders to copy to “\(node.parent == nil ? phone.name : node.name)”")
        guard !sources.isEmpty else { return }
        runPhoneJob("Copying to phone", on: phone) { store, job in
            let files = try Self.androidFiles(store)
            var outcomes: [PhoneFiles.Outcome] = []
            for (i, url) in sources.enumerated() {
                Task { @MainActor in job.detail = "\(i + 1) of \(sources.count): \(url.lastPathComponent)" }
                if job.token.isCancelled { outcomes.append(.init(path: url.path, error: "Stopped.")); continue }
                do {
                    try files.copyToPhone(url, into: folder, isStopped: { job.token.isCancelled })
                    outcomes.append(.init(path: url.path))
                } catch { outcomes.append(.init(path: url.path, error: error.localizedDescription)) }
            }
            let n = outcomes.filter { $0.error == nil }.count
            return PhoneResult(outcomes: outcomes, message: "Copied \(n) item\(n == 1 ? "" : "s") to the phone")
        } finished: { [weak self] in self?.toast = Toast(text: $0.message) }
    }

    // MARK: Looking at files

    /// Copies a file to a temporary place on the Mac, unless that was done before, and hands it over.
    func previewPhoneFile(_ node: FileNode, then show: @escaping @MainActor (URL) -> Void) {
        guard isInTree(node), !node.isDirectory else { return }
        let key = PhonePreviews.key(root: scanRoot, node: node)
        if let url = PhonePreviews.existing(key) { show(url); return }
        guard let phone = phoneForChanges() else { return }
        let path = node.path, size = node.logicalSize
        let folder: URL
        do { folder = try PhonePreviews.makeFolder(for: size) } catch { notice = error.localizedDescription; return }
        if let v = VolumeInfo(url: folder), v.total > 0, max(v.available, v.availableImportant) < size + 1_000_000_000 {
            notice = "There isn't enough space on \(v.name) to copy this file for a preview."
            return
        }
        let name = node.name
        runPhoneJob("Getting preview", on: phone, changesPhone: false) { files, job in
            let meter = CopyMeter()
            defer { meter.stop() }
            let url = try files.copyToMac(path, into: folder, isStopped: { job.token.isCancelled }) { part in
                meter.start(part) { now in
                    Task { @MainActor in
                        job.detail = name
                        if size > 0 { job.fraction = min(1, Double(now) / Double(size)) }
                    }
                }
            }
            return PhoneResult(url: url)
        } finished: { r in
            guard let url = r.url else { return }
            PhonePreviews.add(key, url: url, size: size)
            show(url)
        }
    }

    // MARK: Deleting

    func deleteFromPhone(_ request: TrashRequest) {
        guard let phone = request.phone else { return }
        let items = request.items
        // Items without a node come from the list of empty folders, which may have been filled since.
        let empty = Set(items.filter { $0.node == nil }.map(\.path))
        runPhoneJob("Deleting from phone", on: phone) { files, job in
            let outcomes = files.delete(items.map(\.path), emptyFolders: empty, isStopped: { job.token.isCancelled }) { n in
                Task { @MainActor in job.fraction = Double(n) / Double(items.count); job.detail = "\(n + 1) of \(items.count)" }
            }
            return PhoneResult(outcomes: outcomes, message: "")
        } finished: { [weak self] r in
            guard let self else { return }
            let gone = Set(r.outcomes.filter { $0.error == nil }.map(\.path))
            let removed = items.filter { gone.contains($0.path) }
            guard !removed.isEmpty else { return }
            toast = Toast(text: "Deleted \(plural(removed.count)) from the phone · \(bytes(removed.reduce(0) { $0 + $1.size }))")
            // Shown right away. The scan that follows checks it.
            if result?.rootPath == phone.root { await applyRemoval(removed) }
        }
    }

    // MARK: Uninstalling

    func requestUninstall(_ apps: [PhoneApp]) {
        let allowed = apps.filter { !$0.isSystem }
        guard let phone = phoneForChanges() else { return }
        guard !allowed.isEmpty else { notice = "Apps that came with the phone can't be uninstalled from here."; return }
        uninstallRequest = UninstallRequest(apps: allowed, phone: phone)
    }

    func uninstall(_ request: UninstallRequest) {
        uninstallRequest = nil
        let apps = request.apps, serial = request.phone.serial
        let isIPhone = request.phone.isIPhone
        runPhoneJob("Uninstalling", on: request.phone, needsFiles: false) { _, job in
            var outcomes: [PhoneFiles.Outcome] = []
            for (i, app) in apps.enumerated() {
                Task { @MainActor in job.fraction = Double(i) / Double(apps.count); job.detail = app.name }
                if job.token.isCancelled { outcomes.append(.init(path: app.id, error: "Stopped.")); continue }
                do {
                    if isIPhone {
                        guard let tools = IPhoneTools.find() else { throw PhoneError.failed("The tool ideviceinstaller wasn't found.") }
                        try tools.uninstall(app.id, serial: serial)
                    } else {
                        guard let adb = ADB.find() else { throw PhoneError.toolMissing }
                        try PhoneApps.uninstall(app.id, adb: adb, serial: serial)
                    }
                    outcomes.append(.init(path: app.id))
                } catch { outcomes.append(.init(path: app.id, error: error.localizedDescription)) }
            }
            return PhoneResult(outcomes: outcomes)
        } finished: { [weak self] r in
            guard let self else { return }
            let n = r.outcomes.filter { $0.error == nil }.count
            if n > 0 { toast = Toast(text: "Uninstalled \(n) app\(n == 1 ? "" : "s")") }
            await loadPhoneApps()
        }
    }

    // MARK: Running

    struct PhoneResult: Sendable {
        var outcomes: [PhoneFiles.Outcome] = []
        var message = ""
        var url: URL?
    }

    private func runPhoneJob(_ title: String, on phone: PhoneStorage, _ work: @escaping @Sendable (PhoneStore, PhoneJob) throws -> String) {
        runPhoneJob(title, on: phone, changesPhone: true) { PhoneResult(message: try work($0, $1)) }
            finished: { [weak self] in self?.toast = Toast(text: $0.message) }
    }

    private func runPhoneJob(_ title: String, on phone: PhoneStorage, changesPhone: Bool = true, needsFiles: Bool = true,
                             _ work: @escaping @Sendable (PhoneStore, PhoneJob) throws -> PhoneResult,
                             finished: @escaping @MainActor (PhoneResult) async -> Void) {
        guard phoneJob == nil else { toast = Toast(text: "Wait until the current phone task is finished, or stop it."); return }
        let store: PhoneStore
        do { store = needsFiles ? try phoneStore(phone) : NoFiles() } catch { notice = error.localizedDescription; return }
        let job = PhoneJob("\(title) – \(phone.name)")
        phoneJob = job
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: title)
        Task {
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let outcome = await Self.blocking { () -> Result<PhoneResult, Error> in
                Result { try work(store, job) }
            }
            phoneJob = nil
            switch outcome {
            case .success(let r):
                await finished(r)
                let failed = r.outcomes.filter { $0.error != nil }
                if !failed.isEmpty {
                    notice = "\(plural(failed.count)) couldn't be finished:\n" + failed.prefix(6).map { "\(($0.path as NSString).lastPathComponent): \($0.error ?? "")" }.joined(separator: "\n")
                        + (failed.count > 6 ? "\n…" : "")
                }
            case .failure where job.token.isCancelled: toast = Toast(text: "Stopped.")
            case .failure(let error): notice = error.localizedDescription
            }
            if changesPhone { rescanPhone(phone.root) }
        }
    }

    private nonisolated static func androidFiles(_ store: PhoneStore) throws -> PhoneFiles {
        guard let files = store as? PhoneFiles else { throw PhoneError.failed("An iPhone doesn't allow this.") }
        return files
    }

    /// For tasks that only concern apps.
    private struct NoFiles: PhoneStore {
        func copyToMac(_ path: String, into folder: URL, isStopped: @escaping PhoneFiles.Stop, started: (URL) -> Void) throws -> URL { throw PhoneError.interrupted }
        func delete(_ paths: [String], emptyFolders: Set<String>, isStopped: @escaping PhoneFiles.Stop, progress: (Int) -> Void) -> [PhoneFiles.Outcome] { [] }
    }

    /// Reads the phone again after a change, once a scan that started before it is done.
    private func rescanPhone(_ root: String) {
        guard result?.rootPath == root else { return }
        if scanJob != nil { phoneChangedDuringScan = root } else { startScan(root: root) }
    }
}

/// Measures a copy while it grows.
private final class CopyMeter: @unchecked Sendable {
    private var timer: DispatchSourceTimer?

    func start(_ url: URL, report: @escaping @Sendable (Int64) -> Void) {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now(), repeating: 1)
        t.setEventHandler { report(Self.size(of: url)) }
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil }

    private static func size(of url: URL) -> Int64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return 0 }
        guard st.st_mode & S_IFMT == S_IFDIR else { return Int64(st.st_size) }
        var sum: Int64 = 0
        for case let u as URL in FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) ?? .init() {
            sum += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return sum
    }
}

/// Progress of a phone task, at the bottom of the window.
struct PhoneJobBar: View {
    let job: PhoneJob
    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text(job.title).fontWeight(.medium).lineLimit(1)
                if let f = job.fraction { ProgressView(value: f).frame(width: 140) }
                Text(job.detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                Button(job.isStopping ? "Stopping…" : "Stop") { job.stop() }.disabled(job.isStopping)
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .background(.bar)
    }
}
