import XCTest
@testable import DiskLensCore

/// Uses a folder on the Mac as the phone, behind a stand-in for adb. Never touches a real phone.
final class PhoneFilesTests: XCTestCase {
    private let fm = FileManager.default
    private var temp: URL!
    private var files: PhoneFiles!
    private var phone: String { files.storage.path }

    override func setUpWithError() throws {
        temp = URL(fileURLWithPath: fm.temporaryDirectory.path).appendingPathComponent("disklens-phone-\(UUID().uuidString)")
        for d in ["phone/DCIM", "phone/Mine", "mac"] { try fm.createDirectory(at: temp.appendingPathComponent(d), withIntermediateDirectories: true) }
        let adb = temp.appendingPathComponent("adb")
        try """
        #!/bin/bash
        shift 2
        case "$1" in
          shell) exec /bin/bash -c "$4";;
          pull) [ -e "$(dirname "$4")/../fail" ] && { printf part > "$4"; echo 'adb: error: failed to copy' >&2; exit 1; }; exec cp -pR "$3" "$4";;
          push) exec cp -pR "$2" "$3";;
        esac
        """.write(to: adb, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        files = PhoneFiles(adb: ADB(url: adb), storage: PhoneStorage(serial: "S1", name: "Phone", androidVersion: "16",
                                                                   path: temp.path + "/phone", total: 1, available: 1))
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: temp) }

    private var mac: URL { temp.appendingPathComponent("mac") }
    private func put(_ rel: String, _ text: String) throws {
        let u = temp.appendingPathComponent(rel)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }
    private func names(_ rel: String) -> [String] { ((try? fm.contentsOfDirectory(atPath: temp.path + "/" + rel)) ?? []).sorted() }

    func testRules() {
        let s = PhoneStorage(serial: "S1", name: "Phone", androidVersion: "16", path: "/sdcard", total: 1, available: 1)
        for p in ["/sdcard", "/sdcard/", "/sdcard/DCIM", "/sdcard/dcim/", "/sdcard/Android/data", "/sdcard/./DCIM", "/sdcard/a/../DCIM", "/sdcard2/x", "/data/x"] {
            XCTAssertTrue(PhoneFiles.isProtected(p, in: s), p)
        }
        for p in ["/sdcard/DCIM/a.jpg", "/sdcard/Android/data/com.x", "/sdcard/Mine"] { XCTAssertFalse(PhoneFiles.isProtected(p, in: s), p) }
        for n in ["", " ", "..", "a/b", "a:b", "a\nb", String(repeating: "é", count: 128)] { XCTAssertNotNil(PhoneFiles.problem(withName: n), n) }
        XCTAssertNil(PhoneFiles.problem(withName: "it's $HOME `x` é.txt"))
        XCTAssertEqual(PhoneFiles.freeName("a.jpg") { ["a.jpg", "a 2.jpg"].contains($0) }, "a 3.jpg")
        XCTAssertEqual(PhoneFiles.freeName("My.Folder name") { $0 == "My.Folder name" }, "My.Folder name 2")
        XCTAssertEqual(ADB.quote("a'é\n1"), "$'a\\047\\303\\251\\0121'")
        let many = (0..<500).map { "/sdcard/folder/\($0)" }
        XCTAssertEqual(PhoneFiles.batches(many).flatMap { $0 }, many)
    }

    func testRenameAndNewFolder() throws {
        try put("phone/Mine/b.txt", "1"); try put("phone/Mine/c.txt", "2")
        try files.rename(phone + "/Mine/b.txt", to: "B.txt")
        try files.rename(phone + "/Mine/c.txt", to: "日本 `c` $x's.txt")
        XCTAssertEqual(Set(names("phone/Mine")), ["B.txt", "日本 `c` $x's.txt"])
        XCTAssertThrowsError(try files.rename(phone + "/Mine/B.txt", to: "日本 `c` $x's.txt"))
        XCTAssertThrowsError(try files.rename(phone + "/DCIM", to: "x"))
        try files.makeFolder("New é", in: phone + "/Mine")
        XCTAssertThrowsError(try files.makeFolder("New é", in: phone + "/Mine"))
        XCTAssertThrowsError(try files.makeFolder("x", in: temp.path + "/mac"))
        XCTAssertEqual(names("phone/Mine").count, 3)
    }

    func testDelete() throws {
        try put("phone/Mine/a b's.txt", "1"); try put("phone/Mine/sub/x", "2"); try put("mac/keep", "3"); try put("phone/DCIM/p.jpg", "4")
        let out = files.delete(["/Mine/a b's.txt", "/Mine/sub", "/Mine/nothing", "/DCIM", "/../mac/keep", ""].map { phone + $0 })
        XCTAssertEqual(out.map { $0.error == nil }, [true, true, false, false, false, false])
        XCTAssertEqual(names("phone/Mine"), [])
        XCTAssertEqual(names("phone/DCIM"), ["p.jpg"])
        XCTAssertEqual(names("mac"), ["keep"])
        // A folder that was empty during the scan may have been filled since.
        try put("phone/Mine/filled/new.txt", "5")
        try fm.createDirectory(atPath: phone + "/Mine/empty", withIntermediateDirectories: true)
        let both = [phone + "/Mine/filled", phone + "/Mine/empty"]
        XCTAssertEqual(files.delete(both, emptyFolders: Set(both)).map { $0.error == nil }, [false, true])
        XCTAssertEqual(names("phone/Mine/filled"), ["new.txt"])
        XCTAssertNotNil(files.delete([phone + "/DCIM/p.jpg"], isStopped: { true })[0].error)
        XCTAssertEqual(names("phone/DCIM"), ["p.jpg"])
    }

    func testCopyingNeverReplaces() throws {
        try put("mac/up/Señor's/phötö.jpg", "photo"); try put("mac/up/a:b.txt", "x")
        for _ in 0..<2 { try files.copyToPhone(mac.appendingPathComponent("up/Señor's"), into: phone + "/Mine") }
        try files.copyToPhone(mac.appendingPathComponent("up/a:b.txt"), into: phone + "/Mine")
        XCTAssertEqual(names("phone/Mine"), ["Señor's", "Señor's 2", "a_b.txt"])
        XCTAssertThrowsError(try files.copyToPhone(mac.appendingPathComponent("missing"), into: phone + "/Mine"))
        XCTAssertEqual(names("phone/Mine").count, 3)

        let out = temp.appendingPathComponent("out")
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        for _ in 0..<2 { _ = try files.copyToMac(phone + "/Mine/Señor's", into: out) }
        XCTAssertEqual(names("out"), ["Señor's", "Señor's 2"])
        XCTAssertEqual(fm.contents(atPath: out.path + "/Señor's 2/phötö.jpg"), Data("photo".utf8))
        // A copy that breaks off leaves nothing behind.
        try put("out/fail", "")
        XCTAssertThrowsError(try files.copyToMac(phone + "/Mine/a_b.txt", into: out))
        XCTAssertEqual(names("out"), ["Señor's", "Señor's 2", "fail"])
    }

    func testOnlyMatchingCopiesAreDeleted() throws {
        for (n, t) in [("same é.txt", "1"), ("changed.txt", "2"), ("sub/deep.txt", "3"), ("line\nbreak.txt", "4")] { try put("phone/Mine/f/" + n, t) }
        try fm.createDirectory(atPath: phone + "/Mine/f/empty", withIntermediateDirectories: true)
        let copy = try files.copyToMac(phone + "/Mine/f", into: mac)
        try put("phone/Mine/f/changed.txt", "9"); try put("phone/Mine/f/added.txt", "5")
        XCTAssertNotNil(try files.deleteCopied(phone + "/Mine/f", copy: copy).error)
        XCTAssertEqual(names("phone/Mine/f"), ["added.txt", "changed.txt", "line\nbreak.txt"])
        XCTAssertEqual(names("mac/f").count, 5)

        try put("phone/Mine/g/a.txt", "1")
        XCTAssertNil(try files.deleteCopied(phone + "/Mine/g", copy: files.copyToMac(phone + "/Mine/g", into: mac)).error)
        XCTAssertNil(try files.deleteCopied(phone + "/Mine/f/added.txt", copy: files.copyToMac(phone + "/Mine/f/added.txt", into: mac)).error)
        XCTAssertEqual(names("phone/Mine"), ["f"])
        XCTAssertThrowsError(try files.deleteCopied(phone + "/DCIM", copy: mac))
    }

    func testUninstalling() throws {
        let adb = temp.appendingPathComponent("adb-apps"), log = temp.appendingPathComponent("log")
        // Only notes what it was asked to do.
        try """
        #!/bin/bash
        pm() {
          if [ "$1" = list ]; then echo package:com.a.one; echo package:com.a.stuck; return; fi
          echo "$@" >> '\(log.path)'
          [ "$4" = com.a.stuck ] && echo 'Failure [DELETE_FAILED_DEVICE_POLICY_MANAGER]' || echo Success
        }
        eval "$6"
        """.write(to: adb, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        let tool = ADB(url: adb)
        try PhoneApps.uninstall("com.a.one", adb: tool, serial: "S1")
        for id in ["com.a.stuck", "com.a", "com.a.system", "com-a-one"] {
            XCTAssertThrowsError(try PhoneApps.uninstall(id, adb: tool, serial: "S1"), id)
        }
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "uninstall --user 0 com.a.one\nuninstall --user 0 com.a.stuck\n")
        for id in ["", "-k", ".a", "a b", "a'b", "a;b", "a\nb", "é.a"] { XCTAssertFalse(PhoneApps.isValid(id: id), id) }
    }

    func testDuplicates() throws {
        for (n, t) in [("DCIM/a é.jpg", "same"), ("Mine/b's.jpg", "same"), ("Mine/c.jpg", "diff"), ("Mine/gone.jpg", "same"), ("Mine/locked.jpg", "same"),
                       ("Mine/x1", "12345"), ("Mine/x2", "54321"), ("Mine/lonely", "123456")] { try put("phone/" + n, t) }
        let root = FileNode(name: phone, isDirectory: true)
        for d in ["DCIM", "Mine"] {
            let dir = FileNode(name: d, isDirectory: true)
            root.attach(dir)
            for n in names("phone/" + d) {
                let f = FileNode(name: n, isDirectory: false)
                f.logicalSize = Int64(fm.contents(atPath: phone + "/" + d + "/" + n)!.count); f.size = 4096
                dir.attach(f)
            }
        }
        try fm.removeItem(atPath: phone + "/Mine/gone.jpg")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: phone + "/Mine/locked.jpg")
        let candidates = DuplicateFinder.candidates(in: ScanIndex(root: root).items, minSize: 1)
        XCTAssertEqual(candidates.count, 7)
        let groups = try DuplicateFinder.find(candidates, on: files, progress: { p, _ in XCTAssertTrue((0...1).contains(p)) }, isCancelled: { false })
        XCTAssertEqual(groups.map { Set($0.files.map(\.name)) }, [["a é.jpg", "b's.jpg"]])
        XCTAssertEqual(try DuplicateFinder.find(candidates, on: files, progress: { _, _ in }, isCancelled: { true }).count, 0)
        XCTAssertEqual(try DuplicateFinder.find([], on: files, progress: { _, _ in }, isCancelled: { false }).count, 0)
    }
}
