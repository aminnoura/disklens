import XCTest
@testable import DiskLensCore

final class AndroidTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(_ path: String, _ size: Int64 = 3452, dir: Bool = false) -> String {
        "\(dir ? "41f8" : "81f8")|\(size)|\((size + 4095) / 4096 * 8)|1799990000|\(path)\n"
    }

    private func sampleTree() -> PhoneTree {
        let t = PhoneTree(rootPath: "/sdcard", threshold: 100_000, now: now)
        for r in [
            record(".", dir: true), record("./DCIM", dir: true), record("./DCIM/a.mp4", 5_000_000),
            record("./DCIM/odd|name\nhere.jpg", 300_000), record("./DCIM/.trashed-1-b.jpg", 200_000),
            record("./DCIM/small.jpg", 1000), record("./Empty", dir: true), record("./Locked", dir: true),
            record("./Notes", dir: true), record("./Notes/a.txt", 500),
            record("./Android", dir: true), record("./Android/data", dir: true), record("./Android/data/x", dir: true),
            record("./Android/data/x/blob", 400_000), record("./Android/data/x/cache", dir: true), record("./Android/data/x/cache/c.jpg", 150_000),
            record("./app.apk", 900_000), "garbage",
        ] { t.add(record: r) }
        return t
    }

    func testTreeTotalsAndCategories() throws {
        let (root, stats) = sampleTree().finish(unreadable: ["/sdcard/Locked"])
        XCTAssertEqual(root.fileCount, 8)
        XCTAssertEqual(root.dirCount, 8)
        XCTAssertEqual(stats.fileCount, 8)
        XCTAssertEqual(stats.totalSize, root.size)
        XCTAssertEqual(stats.totalLogical, root.logicalSize)
        XCTAssertEqual(stats.emptyDirs, ["/sdcard/Empty"])
        XCTAssertEqual(stats.inaccessibleCount, 1)
        XCTAssertEqual(root.descendant(atPath: "/sdcard/DCIM/a.mp4")?.category, .videos)
        XCTAssertNotNil(root.descendant(atPath: "/sdcard/DCIM/odd|name\nhere.jpg"))
        XCTAssertEqual(stats.category(.trash).count, 1)
        XCTAssertEqual(stats.category(.caches).count, 1)
        XCTAssertEqual(stats.category(.archives).count, 1)
        XCTAssertEqual(root.descendant(atPath: "/sdcard/Android/data/x/blob")?.category, .appData)
        // Too small to keep, but counted.
        XCTAssertNil(root.descendant(atPath: "/sdcard/Notes"))
        XCTAssertGreaterThan(root.smallCount, 0)
    }

    func testTotalsStayExactAfterRemoval() throws {
        let (root, stats) = sampleTree().finish(unreadable: [])
        let r = ScanResult(rootPath: "android@S1/sdcard", root: root, stats: stats, date: now, duration: 1, threshold: 100_000, wasCancelled: false)
        let copy = try ScanCache.decode(ScanCache.encode(r))
        XCTAssertEqual(copy.rootPath, r.rootPath)
        XCTAssertEqual(copy.root.size, root.size)
        for name in ["/sdcard/DCIM", "/sdcard/Android"] {
            r.remove(try XCTUnwrap(root.descendant(atPath: name)))
            XCTAssertEqual(stats.totalSize, root.size)
            XCTAssertEqual(stats.fileCount, Int(root.fileCount))
        }
    }

    func testParsing() {
        XCTAssertEqual(ADB.parseConnections("* daemon started successfully\nList of devices attached\nS1\tdevice\nS2\tunauthorized\n\n"),
                       [PhoneConnection(serial: "S1", state: "device"), PhoneConnection(serial: "S2", state: "unauthorized")])
        let s = ADB.parseStorages("""
        name=null
        model=Pixel 9
        android=16
        df=/sdcard|/dev/fuse      1000 600 400  60% /storage/emulated
        df=/storage/12AB-34CD|/dev/fuse 50 10 40 20% /storage/12AB-34CD
        """, serial: "S1")
        XCTAssertEqual(s.map(\.name), ["Pixel 9", "Pixel 9 – SD card 12AB-34CD"])
        XCTAssertEqual(s[0].volume.used, 600 * 1024)
        XCTAssertEqual(s[0].root, "android@S1/sdcard")
        XCTAssertTrue(PhoneStorage.isPhone(root: s[1].root))
        XCTAssertFalse(PhoneStorage.isPhone(root: "/sdcard"))
        XCTAssertEqual(AndroidScanner.unreadable(in: "find: ./Android/data/a b: Permission denied\nstat: x\n", root: "/sdcard"), ["/sdcard/Android/data/a b"])
    }

    // MARK: With a stand-in for adb

    private func scan(script: String, progress: ScanProgress = ScanProgress()) throws -> ScanResult? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fake-adb-\(UUID().uuidString)")
        try ("#!/bin/sh\n" + script).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        defer { try? FileManager.default.removeItem(at: url) }
        let storage = PhoneStorage(serial: "S1", name: "Phone", androidVersion: "16", path: "/sdcard", total: 1, available: 1)
        return try AndroidScanner(adb: ADB(url: url), storage: storage, threshold: 0, progress: progress).scanSync()
    }

    private let listing = "printf '\\00141f8|100|8|1799990000|.\\n\\00181f8|5|8|1799990000|./a.txt\\n'\n"

    func testScanNeedsTheWholeList() throws {
        let r = try XCTUnwrap(scan(script: listing + "printf '\\001END\\n'; echo 'find: ./x: Permission denied' >&2"))
        XCTAssertEqual(r.root.fileCount, 1)
        XCTAssertEqual(r.stats.inaccessible, ["/sdcard/x"])
        XCTAssertThrowsError(try scan(script: listing)) { XCTAssertEqual($0 as? PhoneError, .interrupted) }
        XCTAssertThrowsError(try scan(script: listing + "printf '\\001END\\n'; echo 'xargs: Argument list too long' >&2"))
    }

    func testStoppingAStalledPhone() throws {
        let p = ScanProgress()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { p.cancel() }
        let start = Date()
        XCTAssertNil(try scan(script: listing + "exec sleep 20", progress: p))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// Reads a connected phone: DISKLENS_PHONE=1 swift test --filter testRealPhone
    func testRealPhone() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DISKLENS_PHONE"] != nil)
        let adb = try XCTUnwrap(ADB.find())
        let phone = try XCTUnwrap(adb.connections()?.first(where: \.isReady))
        let storage = try XCTUnwrap(adb.storages(of: phone.serial).first)
        let r = try XCTUnwrap(AndroidScanner(adb: adb, storage: storage, threshold: 512 * 1024).scanSync())
        func count(_ type: String) throws -> Int {
            let out = adb.run(["-s", phone.serial, "shell", "-n", "-T", "cd /sdcard && find . \(type) 2>/dev/null | wc -l"], timeout: 60)
            return try XCTUnwrap(out.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
        }
        let folders = try count("-type d"), all = try count("")
        print("phone: \(r.stats.fileCount) files, \(r.stats.dirCount) folders, \(r.root.size) bytes, \(storage.volume.used) used, \(r.duration) s; expected \(all - folders) files, \(folders) folders")
        // The phone may be in use meanwhile.
        XCTAssertEqual(r.stats.fileCount, all - folders, accuracy: 50)
        XCTAssertEqual(r.stats.dirCount, folders, accuracy: 20)
        XCTAssertEqual(r.stats.totalSize, r.root.size)
        XCTAssertLessThan(r.root.size, storage.volume.used)
    }
}
