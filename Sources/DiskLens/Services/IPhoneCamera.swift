import DiskLensCore
import Foundation
import ImageCaptureCore

/// Finds iPhones and iPads connected to the Mac, through Apple's own framework for cameras.
@MainActor
final class IPhoneWatcher: NSObject, @preconcurrency ICDeviceBrowserDelegate {
    private let browser = ICDeviceBrowser()
    private(set) var cameras: [String: IPhoneCamera] = [:]
    var changed: () -> Void = {}

    func start() {
        guard !browser.isBrowsing else { return }
        browser.delegate = self
        if let mask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue) { browser.browsedDeviceTypeMask = mask }
        browser.start()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        // Other cameras, and Android phones, are left alone.
        guard let camera = device as? ICCameraDevice, device.usbVendorID == 0x05ac || ["iPhone", "iPad"].contains(device.productKind ?? ""),
              let serial = device.serialNumberString ?? device.uuidString, !serial.isEmpty else { return }
        cameras[serial] = IPhoneCamera(camera)
        changed()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        for (serial, camera) in cameras where camera.device === device {
            camera.disconnect()
            cameras[serial] = nil
        }
        changed()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, deviceDidChangeName device: ICDevice) { changed() }
}

/// One iPhone. Apple's framework is only used on the main thread, while the calls that wait run on another one.
final class IPhoneCamera: NSObject, PhotoDevice, @unchecked Sendable {
    let device: ICCameraDevice
    // Used on the main thread only.
    private var isReady = false
    private var problem: String?
    private var isGone = false
    private var files: [String: ICCameraFile] = [:]
    private var ids: [ObjectIdentifier: String] = [:]
    private var deleted = Set<String>()
    private var lastID = 0

    init(_ device: ICCameraDevice) {
        self.device = device
        super.init()
        device.delegate = self
    }

    @MainActor var name: String { device.name ?? "iPhone" }

    /// Why photos can't be deleted, or nil if they can.
    @MainActor var deleteProblem: String? {
        if device.capabilities.contains(ICDeviceCapability.cameraDeviceCanDeleteOneFile.rawValue) { return nil }
        return device.iCloudPhotosEnabled
            ? "This iPhone uses iCloud Photos, so it doesn't let other devices delete its photos and videos. Delete them in the Photos app instead. You can still copy them to your Mac."
            : "This iPhone doesn't let DiskLens delete its photos and videos. You can still copy them to your Mac."
    }

    @MainActor func disconnect() { isGone = true; isReady = false }

    private static let lost = PhoneError.failed("The connection to the iPhone was lost.")
    private static let locked = PhoneError.failed("The iPhone is locked, or doesn't trust this Mac yet. Unlock it, tap Trust if it asks, and try again.")

    /// Waits for an answer that can arrive on any thread. `cancel` runs once if stopped.
    private func wait<T>(timeout: TimeInterval?, isStopped: @escaping PhoneFiles.Stop = { false }, cancel: @escaping @MainActor () -> Void = {},
                         _ start: @MainActor (@escaping @Sendable (T) -> Void) -> Void) throws -> T {
        let box = Answer<T>()
        DispatchQueue.main.sync { MainActor.assumeIsolated { start { box.set($0) } } }
        var end = timeout.map { Date().addingTimeInterval($0) }
        var cancelled = false
        while true {
            if let v = box.wait(0.2) { return v }
            if DispatchQueue.main.sync(execute: { isGone }) { throw Self.lost }
            if !cancelled, isStopped() {
                cancelled = true
                end = Date().addingTimeInterval(15) // for the iPhone to say what it did until then
                DispatchQueue.main.sync { MainActor.assumeIsolated(cancel) }
            }
            if let end, Date() > end { throw cancelled ? PhoneError.failed("Stopped.") : PhoneError.failed("The iPhone didn't answer.") }
        }
    }

    private final class Answer<T>: @unchecked Sendable {
        private let condition = NSCondition()
        private var value: T?
        func set(_ v: T) { condition.lock(); if value == nil { value = v }; condition.signal(); condition.unlock() }
        func wait(_ seconds: TimeInterval) -> T? {
            condition.lock(); defer { condition.unlock() }
            if value == nil { condition.wait(until: Date().addingTimeInterval(seconds)) }
            return value
        }
    }

    // MARK: Listing

    func items(isStopped: @escaping PhoneFiles.Stop, progress: (Double) -> Void) throws -> [PhotoItem]? {
        DispatchQueue.main.sync {
            problem = nil
            device.delegate = self
            guard !device.hasOpenSession else { return }
            isReady = false
            // Otherwise the iPhone offers converted copies, whose sizes are not the real ones.
            device.mediaPresentation = .originalAssets
            device.requestOpenSession()
        }
        var percent = -1, moved = Date()
        while true {
            if isStopped() { return nil }
            let now = DispatchQueue.main.sync { (isReady: isReady, problem: problem, isGone: isGone, percent: device.contentCatalogPercentCompleted, isLocked: device.isAccessRestrictedAppleDevice || device.isLocked) }
            if now.isGone { throw Self.lost }
            if now.isReady { break }
            if now.percent != percent { percent = now.percent; moved = Date(); progress(Double(percent) / 100) }
            let still = Date().timeIntervalSince(moved)
            // Time to unlock it, or to tap Trust.
            if still > 30, now.isLocked { throw Self.locked }
            if let p = now.problem, !now.isLocked || still > 30 { throw PhoneError.failed("The iPhone's photos couldn't be read. \(p)") }
            if still > 120 { throw PhoneError.failed("The iPhone didn't list its photos. Unlock it, connect it again and retry.") }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return DispatchQueue.main.sync { collect() }
    }

    private func collect() -> [PhotoItem] {
        var out: [PhotoItem] = [], seen = Set<ObjectIdentifier>()
        func add(_ item: ICCameraItem, group: String?) {
            guard let file = item as? ICCameraFile, seen.insert(ObjectIdentifier(file)).inserted else { return }
            let id = id(of: file)
            guard !deleted.contains(id) else { return }
            var folders: [String] = [], folder = file.parentFolder
            while let f = folder { if let n = f.name, !n.isEmpty { folders.insert(n, at: 0) }; folder = f.parentFolder }
            let group = group ?? id
            out.append(PhotoItem(id: id, folders: folders, name: file.name ?? file.originalFilename ?? "Untitled", size: max(0, Int64(file.fileSize)),
                                 modified: file.fileModificationDate ?? file.modificationDate ?? file.creationDate ?? .distantPast,
                                 created: file.exifCreationDate ?? file.fileCreationDate ?? file.creationDate ?? .distantPast, group: group))
            for s in file.sidecarFiles ?? [] { add(s, group: group) }
            if let raw = file.pairedRawImage { add(raw, group: group) }
        }
        for item in device.mediaFiles ?? [] { add(item, group: nil) }
        return out
    }

    private func id(of file: ICCameraFile) -> String {
        if let known = ids[ObjectIdentifier(file)] { return known }
        lastID += 1
        // Kept, so that the identifier can't pass to another file.
        ids[ObjectIdentifier(file)] = String(lastID)
        files[String(lastID)] = file
        return String(lastID)
    }

    private func file(_ id: String) throws -> ICCameraFile {
        guard let f = DispatchQueue.main.sync(execute: { isGone || deleted.contains(id) ? nil : files[id] }) else { throw Self.lost }
        return f
    }

    // MARK: Copying

    func download(_ id: String, to folder: URL, name: String, isStopped: @escaping PhoneFiles.Stop) throws {
        let file = try file(id), device = device
        let (saved, error): (String?, String?) = try wait(timeout: nil, isStopped: isStopped, cancel: { device.cancelDownload() }) { done in
            _ = file.requestDownload(options: [.downloadsDirectoryURL: folder, .saveAsFilename: name, .overwrite: false]) { done(($0, $1?.localizedDescription)) }
        }
        if isStopped() { throw PhoneError.failed("Stopped.") }
        if let error { throw PhoneError.failed(error) }
        // The framework may choose another file extension.
        if let saved, saved != name, !FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
            try FileManager.default.moveItem(at: folder.appendingPathComponent((saved as NSString).lastPathComponent), to: folder.appendingPathComponent(name))
        }
    }

    func read(_ id: String, offset: Int64, length: Int64) throws -> Data {
        let file = try file(id)
        let (data, error): (Data?, String?) = try wait(timeout: 60) { done in
            file.requestReadData(atOffset: off_t(offset), length: off_t(length)) { done(($0, $1?.localizedDescription)) }
        }
        guard let data else { throw PhoneError.failed(error ?? "The original couldn't be read again for comparison.") }
        return data
    }

    // MARK: Deleting

    func delete(_ list: [String], isStopped: @escaping PhoneFiles.Stop) throws -> Set<String> {
        if let p = DispatchQueue.main.sync(execute: { MainActor.assumeIsolated { deleteProblem } }) { throw PhoneError.failed(p) }
        let wanted = try list.map { (id: $0, file: try file($0)) }, device = device
        let (done, error): (Set<ObjectIdentifier>, String?) = try wait(timeout: 300, isStopped: isStopped, cancel: { device.cancelDelete() }) { done in
            _ = device.requestDeleteFiles(wanted.map(\.file), deleteFailed: { _ in }) { result, error in
                done((Set((result[.successful] ?? []).map(ObjectIdentifier.init)), error?.localizedDescription))
            }
        }
        let gone = Set(wanted.filter { done.contains(ObjectIdentifier($0.file)) }.map(\.id))
        DispatchQueue.main.sync { deleted.formUnion(gone) }
        if gone.isEmpty, let error { throw PhoneError.failed(error) }
        return gone
    }
}

extension IPhoneCamera: ICCameraDeviceDelegate {
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) { if let error { problem = error.localizedDescription } }
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) { isReady = false }
    func didRemove(_ device: ICDevice) { isGone = true; isReady = false }
    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) { isReady = true }
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        problem = nil
        if !self.device.hasOpenSession { self.device.requestOpenSession() }
    }
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        for i in items { if let id = ids[ObjectIdentifier(i)] { deleted.insert(id) } }
    }
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    // Thousands of thumbnails would only slow the list down.
    func cameraDevice(_ cameraDevice: ICCameraDevice, shouldGetThumbnailOf item: ICCameraItem) -> Bool { false }
    func cameraDevice(_ cameraDevice: ICCameraDevice, shouldGetMetadataOf item: ICCameraItem) -> Bool { false }
}
