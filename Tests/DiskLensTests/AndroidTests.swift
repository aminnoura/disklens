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
        let r = try XCTUnwrap(AndroidScanner(adb: adb, storage: storage, threshold: 0).scanSync())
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
        XCTAssertEqual(ScanIndex(root: r.root).items.count, r.stats.fileCount)
    }

    /// Changes files on a connected phone, only inside an existing test folder:
    /// DISKLENS_PHONE_FOLDER=/sdcard/Download/DiskLens-test-1 swift test --filter testRealPhoneChanges
    func testRealPhoneChanges() throws {
        guard let base = ProcessInfo.processInfo.environment["DISKLENS_PHONE_FOLDER"] else { throw XCTSkip("No test folder given") }
        let name = try XCTUnwrap(base.hasPrefix("/sdcard/Download/DiskLens-test-") ? base.split(separator: "/").last.map(String.init) : nil)
        XCTAssertEqual(base, "/sdcard/Download/" + name)
        let fm = FileManager.default
        let adb = try XCTUnwrap(ADB.find())
        let connection = try XCTUnwrap(adb.connections()?.first(where: \.isReady))
        let storage = try XCTUnwrap(adb.storages(of: connection.serial).first)
        let files = PhoneFiles(adb: adb, storage: storage)
        func list() -> Set<String> {
            let out = adb.run(["-s", connection.serial, "shell", "-n", "-T", "cd \(ADB.quote(base)) && find . -mindepth 1"], timeout: 20) ?? "?"
            return Set(out.split(separator: "\n").map { String($0.dropFirst(2)) })
        }
        let before = list()
        XCTAssertFalse(before.contains("?"))
        let mac = fm.temporaryDirectory.appendingPathComponent(name + "-" + UUID().uuidString)
        defer { try? fm.removeItem(at: mac) }
        let folder = mac.appendingPathComponent("Señor Müller's $x"), out = mac.appendingPathComponent("out")
        try fm.createDirectory(at: folder.appendingPathComponent("sub/empty"), withIntermediateDirectories: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        try Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 / 7) }).write(to: folder.appendingPathComponent("sub/phötö.jpg"))
        try Data("hi".utf8).write(to: folder.appendingPathComponent("b.txt"))

        // To the phone, without replacing.
        try files.makeFolder("run", in: base)
        let run = base + "/run"
        try files.copyToPhone(folder, into: run)
        for _ in 0..<2 { try files.copyToPhone(folder.appendingPathComponent("b.txt"), into: run) }
        XCTAssertTrue(list().isSuperset(of: ["run/Señor Müller's $x/sub/phötö.jpg", "run/b.txt", "run/b 2.txt"]), "\(list())")

        try files.rename(run + "/b.txt", to: "B.txt")
        try files.rename(run + "/b 2.txt", to: "日本 `c`.txt")
        XCTAssertThrowsError(try files.rename(run + "/B.txt", to: "日本 `c`.txt"))
        XCTAssertThrowsError(try files.makeFolder("b.TXT", in: run))
        XCTAssertTrue(list().isSuperset(of: ["run/B.txt", "run/日本 `c`.txt"]), "\(list())")

        // To the Mac. A file that no longer matches its copy must stay.
        let item = run + "/Señor Müller's $x"
        let first = try files.copyToMac(item, into: out), second = try files.copyToMac(item, into: out)
        XCTAssertEqual(second.lastPathComponent, "Señor Müller's $x 2")
        XCTAssertTrue(fm.contentsEqual(atPath: first.path + "/sub/phötö.jpg", andPath: folder.path + "/sub/phötö.jpg"))
        try Data("ho".utf8).write(to: first.appendingPathComponent("b.txt"))
        XCTAssertNotNil(try files.deleteCopied(item, copy: first).error)
        XCTAssertTrue(list().contains("run/Señor Müller's $x/b.txt"))
        XCTAssertFalse(list().contains("run/Señor Müller's $x/sub/phötö.jpg"))
        XCTAssertNil(try files.deleteCopied(item, copy: second).error)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: out.path).count, 2, "no unfinished copies are left")

        XCTAssertEqual(files.delete([run], emptyFolders: [run]).map { $0.error == nil }, [false], "not empty")
        XCTAssertEqual(files.delete([run + "/日本 `c`.txt", run + "/nothing"]).map { $0.error == nil }, [true, false])
        XCTAssertNil(files.delete([run])[0].error)
        XCTAssertEqual(list(), before)
    }

    func testApps() throws {
        let text = """
        #installed
        package:com.sec.thing
        package:com.whatsapp
        package:de.example.photoEditor
        #user
        package:com.whatsapp
        package:de.example.photoEditor
        #disabled
        package:com.sec.thing
        #sizes
        Latency: 3ms [512B Data Write]
        App Size: 600
        Package Names: ["com.sec.thing","com.whatsapp","de.example.photoEditor","com.was.removed"]
        App Sizes: [100,200,300,9]
        App Data Sizes: [0,5000,10,9]
        Cache Sizes: [0,1000,0,0]
        #end
        """
        let apps = try PhoneApps.parse(text)
        XCTAssertEqual(apps.map(\.id), ["com.whatsapp", "de.example.photoEditor", "com.sec.thing"])
        XCTAssertEqual(apps.map(\.name), ["WhatsApp", "Example Photo Editor", "Samsung Thing"])
        XCTAssertEqual(apps.map(\.total), [5200, 310, 100])
        XCTAssertEqual(apps.map(\.isSystem), [false, false, true])
        XCTAssertEqual(apps.map(\.isDisabled), [false, false, true])
        let new = try PhoneApps.parse(text.replacingOccurrences(of: "#disabled", with: "package:com.new.game\n#disabled"))
        XCTAssertEqual(new.filter { !$0.isMeasured }.map(\.id), ["com.new.game"])
        // Sizes that can't be matched to names must not be shown.
        XCTAssertThrowsError(try PhoneApps.parse(text.replacingOccurrences(of: "[0,1000,0,0]", with: "[0,1000]")))
        XCTAssertThrowsError(try PhoneApps.parse(text.replacingOccurrences(of: "#end", with: ""))) { XCTAssertEqual($0 as? PhoneError, .interrupted) }
    }

    func testRealPhoneApps() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DISKLENS_PHONE"] != nil)
        let adb = try XCTUnwrap(ADB.find())
        let phone = try XCTUnwrap(adb.connections()?.first(where: \.isReady))
        let apps = try PhoneApps.load(adb: adb, serial: phone.serial)
        func gb(_ f: (PhoneApp) -> Int64) -> String { String(format: "%.1f", Double(apps.reduce(0) { $0 + f($1) }) / 1e9) }
        print("apps: \(apps.count), \(apps.filter { !$0.isSystem }.count) installed by the user; GB app \(gb(\.appSize)) data \(gb(\.dataSize)) cache \(gb(\.cacheSize))")
        if ProcessInfo.processInfo.environment["DISKLENS_NAMES"] != nil { for a in apps.filter({ !$0.isSystem }) { print("name: \(a.name) = \(a.id)\(a.isMeasured ? "" : " (not measured)")") } }
        XCTAssertTrue(apps.contains { !$0.isSystem && $0.total > 0 })
    }

    /// Only reads.
    func testRealPhoneDuplicates() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DISKLENS_PHONE"] != nil)
        let adb = try XCTUnwrap(ADB.find())
        let phone = try XCTUnwrap(adb.connections()?.first(where: \.isReady))
        let storage = try XCTUnwrap(adb.storages(of: phone.serial).first)
        let r = try XCTUnwrap(AndroidScanner(adb: adb, storage: storage, threshold: 0).scanSync())
        let candidates = DuplicateFinder.candidates(in: ScanIndex(root: r.root).items, minSize: 1_000_000)
        let start = Date()
        let groups = try DuplicateFinder.find(candidates, on: PhoneFiles(adb: adb, storage: storage), progress: { _, _ in }, isCancelled: { false })
        print("duplicates: \(candidates.count) candidates, \(groups.count) groups, \(groups.reduce(0) { $0 + $1.wasted }) bytes extra, \(Date().timeIntervalSince(start)) s")
        if let out = ProcessInfo.processInfo.environment["DISKLENS_GROUPS"] {
            try groups.map { g in g.files.map { "\(g.fileSize)|\($0.path)" }.joined(separator: "\n") }.joined(separator: "\n\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
    }

    func testCleanup() throws {
        let t = PhoneTree(rootPath: "/sdcard", threshold: 0, now: now)
        var made: Set<String> = []
        func put(_ path: String, _ size: Int64 = 5000, days: Int = 0) {
            let parts = path.split(separator: "/").map(String.init)
            for i in 0..<parts.count {
                let p = "./" + parts[0..<i].joined(separator: "/")
                if i == 0 ? made.insert(".").inserted : made.insert(p).inserted { t.add(record: record(i == 0 ? "." : p, dir: true).replacingOccurrences(of: "1799990000", with: "1700000000")) }
            }
            t.add(record: record("./" + path, size).replacingOccurrences(of: "1799990000", with: "\(1_800_000_000 - days * 86_400)"))
        }
        let big: Int64 = 60_000_000
        let wa = "Android/media/com.whatsapp/WhatsApp/", tg = "Android/data/org.telegram.messenger.web/"
        for p in ["Android/data/a.b/cache/x", "Android/data/a.b/files/cache/x", "Android/data/a.b/files/save.db", "Pictures/.thumbnails/1.jpg",
                  "DCIM/Camera/a.jpg", "DCIM/.trashed-1-b.jpg", "Android/.Trash/com.sec.android.gallery3d/u/c.jpg", "Android/.Trash/com.sec.android.gallery3d/.nomedia",
                  "Mine/app.apk", "Download/new.apk", tg + "cache/x.apk", tg + "files/Telegram/Telegram Video/small.mp4"] { put(p) }
        for p in ["Download/old.pdf", "Download/old.apk", "Download/Old/a/x", "Download/Mixed/a/x", "Documents/old.pdf"] { put(p, days: 200) }
        put("Download/Mixed/b/new", days: 1)
        for p in [tg + "files/Telegram/Telegram Video/v.mp4", tg + "files/other.db", "Telegram/t.zip", wa + "Media/v.mp4", wa + "Media/odd.crypt15",
                  wa + "Databases/msgstore.db.crypt15", wa + "Backups/v.zip", "WhatsApp/Media/w.mp4", "WhatsApp/Databases/w.zip", "DCIM/Camera/v.mp4",
                  "Android/data/a.b/files/v.mp4"] { put(p, big) }
        let (root, _) = t.finish(unreadable: [])
        func found(_ excluded: [String] = []) -> [String: Set<String>] {
            let all = CleanupAnalyzer.analyzePhone(root: root, index: ScanIndex(root: root), options: .init(downloadsDays: 90, excluded: excluded), now: now)
            return Dictionary(uniqueKeysWithValues: all.map { ($0.id, Set($0.items.map { String($0.path.dropFirst(8)) })) })
        }
        XCTAssertEqual(found(), [
            "phonecaches": ["Android/data/a.b/cache"], "phonethumbnails": ["Pictures/.thumbnails"],
            "phonetrash": ["DCIM/.trashed-1-b.jpg", "Android/.Trash/com.sec.android.gallery3d/u/c.jpg"],
            "phonedownloads": ["Download/old.pdf", "Download/old.apk", "Download/Old"],
            "phoneinstallers": ["Mine/app.apk", "Download/new.apk"],
            "phonetelegram": [tg + "cache", tg + "files/Telegram/Telegram Video/v.mp4", "Telegram/t.zip"],
            "phonechats": [wa + "Media/v.mp4", "WhatsApp/Media/w.mp4"],
        ])
        let fewer = found(["/sdcard/Android", "/sdcard/Download/Old"])
        XCTAssertNil(fewer["phonecaches"])
        XCTAssertEqual(fewer["phonedownloads"], ["Download/old.pdf", "Download/old.apk"])
        XCTAssertEqual(PhoneApps.owner(ofPath: "/sdcard/" + wa + "Media/v.mp4"), "WhatsApp")
        XCTAssertNil(PhoneApps.owner(ofPath: "/sdcard/Download/a.b/c"))
    }

    /// Only reads.
    func testRealPhoneCleanup() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DISKLENS_PHONE"] != nil)
        let adb = try XCTUnwrap(ADB.find())
        let phone = try XCTUnwrap(adb.connections()?.first(where: \.isReady))
        let storage = try XCTUnwrap(adb.storages(of: phone.serial).first)
        let r = try XCTUnwrap(AndroidScanner(adb: adb, storage: storage, threshold: 0).scanSync())
        let index = ScanIndex(root: r.root), start = Date()
        let all = CleanupAnalyzer.analyzePhone(root: r.root, index: index, options: .init())
        print("cleanup took \(Date().timeIntervalSince(start)) s")
        for s in all { print("\(s.id) [\(s.risk.title)]: \(s.items.count) items, \(s.total) bytes") }
        let paths = all.flatMap(\.items).map(\.path)
        XCTAssertEqual(Set(paths).count, paths.count)
        for p in paths {
            XCTAssertFalse(PhoneFiles.isProtected(p, in: storage), p)
            XCTAssertFalse(p.contains("/Databases/") || p.contains("/Backups/"), p)
        }
        if let out = ProcessInfo.processInfo.environment["DISKLENS_CLEANUP"] {
            try all.flatMap { s in s.items.map { "\(s.id)|\($0.size)|\($0.path)" } }.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}
