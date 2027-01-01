import XCTest
@testable import DiskLensCore

/// Uses a folder on the Mac in place of an iPhone.
final class IPhoneTests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var phone: URL { base.appendingPathComponent("phone") }
    private var mac: URL { base.appendingPathComponent("mac") }

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("DiskLens-iphone-" + UUID().uuidString)
        try fm.createDirectory(at: mac, withIntermediateDirectories: true)
        for (n, t) in [("DCIM/100APPLE/IMG_0001.HEIC", "photo"), ("DCIM/100APPLE/IMG_0001.MOV", "live"), ("DCIM/100APPLE/IMG_0001.AAE", "edit"),
                       ("DCIM/100APPLE/IMG_E0001.HEIC", "edited"), ("DCIM/100APPLE/IMG_0002.MOV", "video"), ("DCIM/101APPLE/IMG_0001.HEIC", "other"),
                       ("DCIM/101APPLE/IMG_0003.PNG", "shot é")] { try put(n, t) }
    }
    override func tearDown() { try? fm.removeItem(at: base) }

    private func put(_ name: String, _ text: String) throws {
        let u = phone.appendingPathComponent(name)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }
    private func has(_ name: String) -> Bool { fm.fileExists(atPath: phone.appendingPathComponent(name).path) }
    private func text(_ name: String) -> String? { fm.contents(atPath: mac.appendingPathComponent(name).path).map { String(decoding: $0, as: UTF8.self) } }

    /// Can misbehave in the ways a real device might.
    private final class Flaky: PhotoDevice, @unchecked Sendable {
        let real: FolderPhotos
        var cuts = false, changes: String?, refuses = Set<String>(), loses = false, batches: [[String]] = []
        init(_ u: URL) { real = FolderPhotos(u) }
        func items(isStopped: @escaping PhoneFiles.Stop, progress: (Double) -> Void) throws -> [PhotoItem]? { try real.items(isStopped: isStopped, progress: progress) }
        func download(_ id: String, to folder: URL, name: String, isStopped: @escaping PhoneFiles.Stop) throws {
            if cuts { try Data("x".utf8).write(to: folder.appendingPathComponent(name)) } else { try real.download(id, to: folder, name: name, isStopped: isStopped) }
        }
        func read(_ id: String, offset: Int64, length: Int64) throws -> Data {
            if loses { throw PhoneError.interrupted }
            var d = try real.read(id, offset: offset, length: length)
            if let changes, id.hasSuffix(changes) { d[0] ^= 1 }
            return d
        }
        func delete(_ ids: [String], isStopped: @escaping PhoneFiles.Stop) throws -> Set<String> {
            batches.append(ids)
            return try real.delete(ids.filter { !refuses.contains(($0 as NSString).lastPathComponent) }, isStopped: isStopped)
        }
    }

    private func open() throws -> (Flaky, PhotoLibrary, IPhoneFiles) {
        let d = Flaky(phone), l = PhotoLibrary(try XCTUnwrap(d.items(isStopped: { false }, progress: { _ in })))
        return (d, l, IPhoneFiles(device: d, library: l))
    }

    private let one = "/Photos/DCIM/100APPLE/IMG_0001.HEIC"

    func testTree() throws {
        let (_, library, _) = try open()
        let r = library.result(root: "iphone@S1/Photos", started: Date())
        XCTAssertEqual(r.stats.fileCount, 7)
        XCTAssertEqual(r.root.logicalSize, r.stats.totalLogical)
        XCTAssertEqual(r.root.logicalSize, library.files.values.reduce(0) { $0 + $1.size })
        XCTAssertEqual(r.root.descendant(atPath: one)?.category, .images)
        XCTAssertEqual(r.root.descendant(atPath: "/Photos/DCIM/100APPLE/IMG_0002.MOV")?.category, .videos)
        XCTAssertEqual(try ScanCache.decode(ScanCache.encode(r)).root.size, r.root.size)
        XCTAssertEqual(PhotoLibrary([]).result(root: "iphone@S1/Photos", started: Date()).stats.fileCount, 0)
        let phone = PhoneStorage(iPhone: "S1", name: "Mine")
        XCTAssertEqual(phone.root, "iphone@S1/Photos")
        XCTAssertTrue(PhoneStorage.isPhone(root: phone.root) && PhoneStorage.isIPhone(root: phone.root))
        XCTAssertFalse(PhoneStorage.isIPhone(root: "android@S1/sdcard"))
        XCTAssertTrue(PhoneFiles.isProtected("/Photos/DCIM", in: phone))
        XCTAssertFalse(PhoneFiles.isProtected(one, in: phone))
    }

    func testSameNamesAndOddNames() {
        func item(_ id: String, _ name: String, group: String? = nil) -> PhotoItem {
            PhotoItem(id: id, folders: ["a/b"], name: name, size: 1, modified: .distantPast, created: .distantPast, group: group)
        }
        let l = PhotoLibrary([item("1", "x.jpg"), item("2", "x.jpg"), item("3", "a/b|\n.jpg"), item("4", "..", group: "1"), item("5", "y.mov", group: "1")])
        XCTAssertEqual(Set(l.files.keys), ["/Photos/a:b/x.jpg", "/Photos/a:b/x 2.jpg", "/Photos/a:b/a:b|\n.jpg", "/Photos/a:b/_", "/Photos/a:b/y.mov"])
        XCTAssertEqual(l.family(of: "/Photos/a:b/y.mov"), ["/Photos/a:b/_", "/Photos/a:b/y.mov"])
        XCTAssertEqual(l.result(root: "iphone@S1/Photos", started: Date()).stats.fileCount, 5)
    }

    func testPartsBelongTogether() throws {
        let (_, l, _) = try open()
        let parts = ["IMG_0001.AAE", "IMG_0001.HEIC", "IMG_0001.MOV", "IMG_E0001.HEIC"].map { "/Photos/DCIM/100APPLE/" + $0 }
        XCTAssertEqual(l.family(of: one), parts)
        XCTAssertEqual(l.missingParts([one]), parts.filter { $0 != one })
        XCTAssertEqual(l.missingParts(["/Photos/DCIM/100APPLE"]), [])
    }

    func testCopying() throws {
        let (d, _, files) = try open()
        XCTAssertEqual(try files.copyToMac(one, into: mac).lastPathComponent, "IMG_0001.HEIC")
        XCTAssertEqual(try files.copyToMac(one, into: mac).lastPathComponent, "IMG_0001 2.HEIC")
        XCTAssertEqual(text("IMG_0001.HEIC"), "photo")
        _ = try files.copyToMac("/Photos/DCIM", into: mac)
        XCTAssertEqual(text("DCIM/101APPLE/IMG_0003.PNG"), "shot é")
        d.cuts = true
        XCTAssertThrowsError(try files.copyToMac("/Photos/DCIM/100APPLE", into: mac))
        XCTAssertThrowsError(try files.copyToMac("/Photos/none", into: mac))
        XCTAssertThrowsError(try files.copyToMac(one, into: mac, isStopped: { true }))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: mac.path).sorted(), ["DCIM", "IMG_0001 2.HEIC", "IMG_0001.HEIC"])
    }

    func testDelete() throws {
        let (d, l, files) = try open()
        d.refuses = ["IMG_0002.MOV"]
        let out = files.delete([one] + l.missingParts([one]) + ["/Photos/DCIM/100APPLE/IMG_0002.MOV", "/Photos/none"])
        XCTAssertEqual(out.map { $0.error == nil }, [true, true, true, true, false, false])
        XCTAssertFalse(has("DCIM/100APPLE/IMG_0001.HEIC"))
        XCTAssertTrue(has("DCIM/100APPLE/IMG_0002.MOV") && has("DCIM/101APPLE/IMG_0001.HEIC"))
        XCTAssertNotNil(files.delete(["/Photos/DCIM/101APPLE"], isStopped: { true })[0].error)
        XCTAssertTrue(has("DCIM/101APPLE/IMG_0003.PNG"))
        XCTAssertNil(files.delete(["/Photos/DCIM/101APPLE"])[0].error)
        XCTAssertFalse(has("DCIM/101APPLE/IMG_0003.PNG"))
    }

    func testOnlyCompletePhotosAreDeletedAfterCopying() throws {
        let (d, l, files) = try open()
        func copied(_ paths: [String]) throws -> [(path: String, copy: URL)] { try paths.map { ($0, try files.copyToMac($0, into: mac)) } }
        // Without its other parts.
        XCTAssertNotNil(files.deleteCopied(try copied([one]))[0].error)
        // One part differs, so none go.
        let all = try copied([one] + l.missingParts([one]))
        d.changes = "IMG_0001.MOV"
        XCTAssertTrue(files.deleteCopied(all).allSatisfy { $0.error != nil })
        d.changes = nil; d.loses = true
        XCTAssertTrue(files.deleteCopied(all).allSatisfy { $0.error != nil })
        d.loses = false
        XCTAssertTrue(files.deleteCopied(all, isStopped: { true }).allSatisfy { $0.error != nil })
        XCTAssertEqual(d.batches, [])
        XCTAssertTrue(files.deleteCopied(all).allSatisfy { $0.error == nil })
        XCTAssertFalse(has("DCIM/100APPLE/IMG_0001.MOV"))
        // A folder with one bad file keeps only that one.
        d.changes = "IMG_0003.PNG"
        XCTAssertNotNil(files.deleteCopied(try copied(["/Photos/DCIM/101APPLE"]))[0].error)
        XCTAssertTrue(has("DCIM/101APPLE/IMG_0003.PNG"))
        XCTAssertFalse(has("DCIM/101APPLE/IMG_0001.HEIC"))
    }

    func testPartsStayInOneRequest() throws {
        for i in 100..<160 { for e in ["HEIC", "MOV", "AAE"] { try put("DCIM/102APPLE/IMG_0\(i).\(e)", "\(i)") } }
        let (d, _, files) = try open()
        XCTAssertNil(files.delete(["/Photos/DCIM/102APPLE"])[0].error)
        XCTAssertGreaterThan(d.batches.count, 1)
        let photos = d.batches.map { Set($0.map { ($0 as NSString).deletingPathExtension }) }
        XCTAssertEqual(photos.reduce(0) { $0 + $1.count }, 60)
    }

    func testCleanup() throws {
        let now = Date()
        func item(_ n: String, _ size: Int64, days: Double) -> PhotoItem {
            PhotoItem(id: n, folders: ["DCIM"], name: n, size: size, modified: now - days * 86_400, created: now)
        }
        let r = PhotoLibrary([item("a.mov", 300_000_000, days: 1), item("b.mov", 1000, days: 1), item("RPReplay_Final1.mp4", 300_000_000, days: 1),
                              item("old.png", 1000, days: 200), item("new.png", 1000, days: 1), item("c.heic", 1000, days: 900)]).result(root: "iphone@S1/Photos", started: now)
        let out = CleanupAnalyzer.analyzeIPhone(index: ScanIndex(root: r.root), options: .init(downloadsDays: 90), now: now)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: out.map { ($0.id, $0.items.map(\.name)) }),
                       ["iphonevideos": ["a.mov"], "iphonerecordings": ["RPReplay_Final1.mp4"], "iphonescreenshots": ["old.png"]])
    }

    func testLargeLibrary() {
        let items = (0..<50_000).map { i in
            PhotoItem(id: "\(i)", folders: ["DCIM", "\(100 + i / 1000)APPLE"], name: "IMG_\(i / 2).\(i % 2 == 0 ? "HEIC" : "MOV")", size: 1000, modified: .now, created: .now, group: nil)
        }
        let start = Date()
        let l = PhotoLibrary(items), r = l.result(root: "iphone@S1/Photos", started: start)
        XCTAssertEqual(r.stats.fileCount, 50_000)
        XCTAssertEqual(l.missingParts(r.root.children[0].children.flatMap(\.children).filter { $0.ext == "heic" }.map(\.path)).count, 25_000)
        let t = Date().timeIntervalSince(start)
        print("50,000 photos: \(t) s")
        XCTAssertLessThan(t, 20)
    }

    func testTools() throws {
        func plist(_ x: Any) throws -> Data { try PropertyListSerialization.data(fromPropertyList: x, format: .xml, options: 0) }
        let c = try XCTUnwrap(IPhoneTools.parseCapacity(plist(["TotalDiskCapacity": 256_000_000_000, "TotalDataAvailable": 50_000_000_000])))
        XCTAssertEqual(c.total, 256_000_000_000); XCTAssertEqual(c.available, 50_000_000_000)
        XCTAssertNil(IPhoneTools.parseCapacity(try plist(["TotalDiskCapacity": 5])))
        XCTAssertNil(IPhoneTools.parseCapacity(Data("ERROR".utf8)))
        let apps = try IPhoneTools.parseApps(plist([
            ["CFBundleIdentifier": "com.a-b.c", "CFBundleDisplayName": "Chat", "ApplicationType": "User", "StaticDiskUsage": 10, "DynamicDiskUsage": 90],
            ["CFBundleIdentifier": "com.apple.x", "ApplicationType": "System", "StaticDiskUsage": 500], ["CFBundleIdentifier": "com.new", "ApplicationType": "User"], ["Other": 1],
        ] as [[String: Any]]))
        XCTAssertEqual(apps.map(\.id), ["com.apple.x", "com.a-b.c", "com.new"])
        XCTAssertEqual(apps.map(\.isSystem), [true, false, false])
        XCTAssertEqual(apps.map(\.isMeasured), [true, true, false])
        XCTAssertEqual(apps[1].total, 100)
        XCTAssertThrowsError(try IPhoneTools.parseApps(Data()))
        for id in ["com.a-b.c", "A.b_c1"] { XCTAssertTrue(IPhoneTools.isValid(id: id)) }
        for id in ["", "-u", ".a", "a b", "a\n", "a;b"] { XCTAssertFalse(IPhoneTools.isValid(id: id), id) }
    }

    /// Scripts in place of the real tools.
    func testUninstalling() throws {
        func script(_ n: String, _ s: String) throws {
            let u = base.appendingPathComponent(n)
            try Data(("#!/bin/bash\ncd '\(base.path)'\n" + s).utf8).write(to: u)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path)
        }
        let entry = { (id: String, type: String) in "<dict><key>CFBundleIdentifier</key><string>\(id)</string><key>ApplicationType</key><string>\(type)</string></dict>" }
        try Data((entry("com.a", "User") + "\n" + entry("com.keeps", "User") + "\n" + entry("com.sys", "System") + "\n").utf8).write(to: base.appendingPathComponent("apps"))
        try script("idevice_id", "echo 0000-AB12")
        try script("ideviceinfo", "exit 1")
        try script("ideviceinstaller", """
        [ "$1 $2" = "-u 0000-AB12" ] || exit 1
        case "$3" in
          list) echo '<plist version="1.0"><array>'; cat apps; echo '</array></plist>';;
          uninstall) [ "$4" = com.keeps ] || { grep -v ">$4<" apps > new; mv new apps; };;
        esac
        """)
        let t = try XCTUnwrap(IPhoneTools.find(environment: ["PATH": base.path]))
        XCTAssertEqual(try t.apps(of: "0000ab12").count, 3)
        XCTAssertNil(t.capacity(of: "0000AB12"))
        XCTAssertThrowsError(try t.apps(of: "9999"))
        try t.uninstall("com.a", serial: "0000AB12")
        XCTAssertEqual(try t.apps(of: "0000AB12").map(\.id).sorted(), ["com.keeps", "com.sys"])
        for id in ["com.a", "com.sys", "com.keeps", "-k"] { XCTAssertThrowsError(try t.uninstall(id, serial: "0000AB12"), id) }
    }
}
