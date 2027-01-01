import DiskLensCore
import SwiftUI

/// iPhones and iPads. Apple only gives access to photos and videos, and to the list of apps through optional tools.
extension AppModel {
    var isIPhone: Bool { PhoneStorage.isIPhone(root: scanRoot) }
    /// "iPhone" or "phone", for texts.
    var phoneWord: String { isIPhone ? "iPhone" : "phone" }

    func watchIPhones() {
        #if DEBUG
        // A folder on the Mac stands in for an iPhone.
        if let folder = ProcessInfo.processInfo.environment["DISKLENS_IPHONE_FOLDER"] {
            standInIPhone = FolderPhotos(URL(fileURLWithPath: folder))
            iPhones = [PhoneStorage(iPhone: "TEST1", name: "Test iPhone")]
            Task { await measureIPhone("TEST1") }
            return
        }
        #endif
        iPhoneWatcher.changed = { [weak self] in self?.refreshIPhones() }
        iPhoneWatcher.start()
    }

    private func refreshIPhones() {
        let old = iPhones
        iPhones = iPhoneWatcher.cameras.map { serial, camera in
            let known = old.first { $0.serial == serial }
            return PhoneStorage(iPhone: serial, name: camera.name, total: known?.total ?? 0, available: known?.available ?? 0)
        }.sorted { ($0.name, $0.serial) < ($1.name, $1.serial) }
        // Files of a phone that was disconnected can't be reached any more, even when it comes back.
        for p in old where !iPhones.contains(where: { $0.serial == p.serial }) { photoLibraries[p.root] = nil }
        rememberPhoneNames()
        if isPhone { volume = volumeInfo(for: scanRoot) }
        for p in iPhones where !old.contains(where: { $0.serial == p.serial }) { Task { await measureIPhone(p.serial) } }
    }

    /// Needs the optional tools.
    private func measureIPhone(_ serial: String) async {
        let found = await Self.blocking { IPhoneTools.find()?.capacity(of: serial) }
        guard let found, let i = iPhones.firstIndex(where: { $0.serial == serial }) else { return }
        iPhones[i] = PhoneStorage(iPhone: serial, name: iPhones[i].name, total: found.total, available: found.available)
        if scanRoot == iPhones[i].root { volume = volumeInfo(for: scanRoot) }
    }

    private func photoDevice(_ phone: PhoneStorage) -> PhotoDevice? { standInIPhone ?? iPhoneWatcher.cameras[phone.serial] }

    /// Lists the photos and videos, or returns nil when stopped.
    func scanIPhone(_ storage: PhoneStorage, progress: ScanProgress) async -> Result<(ScanResult, ScanIndex)?, Error> {
        await measureIPhone(storage.serial)
        guard let device = photoDevice(storage) else { return .failure(PhoneError.failed("It isn't connected any more.")) }
        let outcome = await Self.blocking { () -> Result<(ScanResult, ScanIndex, PhotoLibrary)?, Error> in
            Result {
                let started = Date()
                guard let items = try device.items(isStopped: { progress.isCancelled }, progress: { _ in }) else { return nil }
                let library = PhotoLibrary(items)
                let r = library.result(root: storage.root, started: started)
                progress.record(files: r.stats.fileCount, folders: r.stats.dirCount, bytes: r.root.size, path: PhotoLibrary.rootPath)
                return (r, ScanIndex(root: r.root), library)
            }
        }
        return outcome.map { found in
            guard let (r, index, library) = found else { return nil }
            photoLibraries[storage.root] = library
            return (r, index)
        }
    }

    /// For copying and deleting.
    func phoneStore(_ phone: PhoneStorage) throws -> PhoneStore {
        guard phone.isIPhone else {
            guard let adb = ADB.find() else { throw PhoneError.toolMissing }
            return PhoneFiles(adb: adb, storage: phone)
        }
        guard let device = photoDevice(phone), let library = photoLibraries[phone.root] else {
            throw PhoneError.failed("The iPhone's photos haven't been listed since it was connected. Scan it again first.")
        }
        return IPhoneFiles(device: device, library: library)
    }

    /// Adds the other parts of each photo, because the iPhone removes them together. Nil if deleting isn't possible.
    func iPhoneItemsToDelete(_ items: [TrashItem], on phone: PhoneStorage) -> [TrashItem]? {
        if let p = iPhoneWatcher.cameras[phone.serial]?.deleteProblem { notice = p; return nil }
        guard let library = photoLibraries[phone.root], let root = result?.root else {
            notice = "Scan the iPhone again before deleting from it."
            return nil
        }
        return items + library.missingParts(items.map(\.path)).compactMap { root.descendant(atPath: $0).map(TrashItem.init(node:)) }
    }
}
