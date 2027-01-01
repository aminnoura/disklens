import SwiftUI
import DiskLensCore

/// Android phones, connected through Google's adb tool, and what they share with iPhones. Changing files is in AppModel+PhoneFiles.
extension AppModel {
    /// The results on screen are from a phone, so nothing that works on Mac files applies to them.
    var isPhone: Bool { PhoneStorage.isPhone(root: scanRoot) }

    func phone(for root: String) -> PhoneStorage? { phones.first { $0.root == root } }

    func volumeInfo(for root: String) -> VolumeInfo? {
        PhoneStorage.isPhone(root: root) ? phone(for: root).flatMap { $0.total > 0 ? $0.volume : nil } : VolumeInfo.containing(root)
    }

    /// Phones can be gone when their saved scan is still on screen, so names are remembered.
    func phoneName(_ root: String) -> String {
        phone(for: root)?.name ?? (UserDefaults.standard.dictionary(forKey: "phoneNames")?[root] as? String) ?? (PhoneStorage.isIPhone(root: root) ? "iPhone" : "Android phone")
    }

    /// Looks for phones while the app is in front, which takes a few milliseconds each time.
    func watchPhones() {
        Task {
            while !Task.isCancelled {
                if NSApp.isActive { await refreshPhones() }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func refreshPhones(force: Bool = false) async {
        while isLookingForPhones {
            guard force else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        isLookingForPhones = true
        defer { isLookingForPhones = false }
        let known = force ? nil : phoneConnections
        let found = await Self.blocking { () -> (hasTool: Bool, connections: [PhoneConnection], storages: [PhoneStorage]?) in
            guard let adb = ADB.find() else { return (false, [], []) }
            guard let connections = adb.connections() else { return (true, known ?? [], nil) }
            if connections == known { return (true, connections, nil) }
            return (true, connections, connections.filter(\.isReady).flatMap { adb.storages(of: $0.serial) })
        }
        hasADB = found.hasTool
        guard let storages = found.storages else { return }
        // A phone that is ready but gave no answer is asked again next time.
        let answered = Set(storages.map(\.serial))
        phoneConnections = found.connections.filter { !$0.isReady || answered.contains($0.serial) }
        guard storages != androidPhones else { return }
        androidPhones = storages
        rememberPhoneNames()
        if isPhone { volume = volumeInfo(for: scanRoot) }
    }

    func rememberPhoneNames() {
        var names = UserDefaults.standard.dictionary(forKey: "phoneNames") ?? [:]
        for s in phones { names[s.root] = s.name }
        UserDefaults.standard.set(names, forKey: "phoneNames")
    }

    func scanPhone(_ job: ScanJob) async {
        let before = result
        if !PhoneStorage.isIPhone(root: job.root) { await refreshPhones(force: true) } // for the current free space
        guard let storage = phone(for: job.root) else {
            scanJob = nil
            notice = "\(phoneName(job.root)) isn't connected. Connect it with a cable, unlock it, and " + (PhoneStorage.isIPhone(root: job.root) ? "tap Trust if it asks." : "check that USB debugging is on.")
            return
        }
        let outcome = storage.isIPhone ? await scanIPhone(storage, progress: job.progress) : await Self.blocking { () -> Result<(ScanResult, ScanIndex)?, Error> in
            Result {
                guard let adb = ADB.find() else { throw PhoneError.toolMissing }
                // Phones hold few enough files to list them all, so small ones can be managed too.
                let scanner = AndroidScanner(adb: adb, storage: storage, threshold: 0, progress: job.progress)
                return try scanner.scanSync().map { ($0, ScanIndex(root: $0.root)) }
            }
        }
        scanJob = nil
        switch outcome {
        case .success(let (r, index)?):
            // Shown right away, unless something else was opened in the meantime.
            await finish(r, index, isShown: result === before || result?.rootPath == r.rootPath)
        case .success(nil):
            toast = Toast(text: "Scan stopped. Nothing was changed.")
        case .failure(let error):
            notice = "\(storage.name) couldn't be scanned.\n\n\(error.localizedDescription)"
        }
        if phoneChangedDuringScan == job.root {
            phoneChangedDuringScan = nil
            if result?.rootPath == job.root { startScan(root: job.root) }
        }
    }

    func loadPhoneApps() async {
        let root = scanRoot
        guard isPhone, !isLoadingPhoneApps else { return }
        if phoneAppsRoot != root { phoneApps = []; phoneAppsRoot = root }
        phoneAppsProblem = nil
        guard let phone = phone(for: root) else {
            phoneAppsProblem = "\(phoneName(root)) isn't connected. Connect it with a cable and unlock it."
            return
        }
        isLoadingPhoneApps = true
        let outcome = await Self.blocking { () -> Result<[PhoneApp], Error> in
            Result {
                if phone.isIPhone {
                    guard let tools = IPhoneTools.find() else {
                        throw PhoneError.failed("The sizes of an iPhone's apps need the free tool ideviceinstaller, which isn't made by Apple. Install it with “brew install ideviceinstaller”, then choose Refresh.")
                    }
                    return try tools.apps(of: phone.serial)
                }
                guard let adb = ADB.find() else { throw PhoneError.toolMissing }
                return try PhoneApps.load(adb: adb, serial: phone.serial)
            }
        }
        isLoadingPhoneApps = false
        // Another phone may have been opened meanwhile.
        guard scanRoot == root else { await loadPhoneApps(); return }
        switch outcome {
        case .success(let apps): phoneApps = apps
        case .failure(let error): phoneAppsProblem = error.localizedDescription
        }
    }

    func showPhoneHelp() {
        notice = """
        To see what uses space on an Android phone:

        1. Install Google's Android Platform Tools (adb) on this Mac\(hasADB ? ", which is done" : ", for example with “brew install android-platform-tools”").
        2. On the phone, open Settings › About phone and tap the build number seven times. Then turn on USB debugging in Developer options.
        3. Connect the phone with a cable, unlock it and allow USB debugging for this Mac.

        To see the photos and videos on an iPhone or iPad, connect it with a cable, unlock it and tap Trust.

        The phone then appears in the disk menu. Nothing on it changes unless you ask for it.
        """
    }

    /// Runs work that waits for another program, away from Swift's shared threads.
    static func blocking<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: work()) }
        }
    }
}
