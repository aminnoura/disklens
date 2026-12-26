import XCTest
@testable import DiskLensCore

final class CoreTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("disklens-test-\(UUID().uuidString)")
        let fm = FileManager.default
        func write(_ rel: String, _ bytes: Int, seed: UInt8 = 1) throws {
            let u = root.appendingPathComponent(rel)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            // The pattern repeats every 256 bytes.
            let block = Data((0..<256).map { UInt8(truncatingIfNeeded: $0 &* Int(seed) &+ Int(seed)) })
            var data = Data(capacity: bytes + 256)
            while data.count < bytes { data.append(block) }
            try data.prefix(bytes).write(to: u)
        }
        try write("Movies/trip.mp4", 3_000_000, seed: 3)
        try write("Movies/clip.mov", 1_200_000, seed: 5)
        try write("Pictures/a.jpg", 400_000, seed: 7)
        try write("Docs/report.pdf", 250_000, seed: 9)
        try write("Docs/copy-of-trip.mp4", 3_000_000, seed: 3) // duplicate of trip.mp4
        try write("proj/node_modules/lib/index.js", 120_000, seed: 11)
        try write("proj/main.swift", 2_000, seed: 13)
        try write("Tools.app/Contents/MacOS/tool", 900_000, seed: 15)
        try fm.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        // Hard link: must be counted once.
        try fm.linkItem(at: root.appendingPathComponent("Movies/clip.mov"), to: root.appendingPathComponent("Docs/clip-link.mov"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func duKilobytes(_ path: String) throws -> Int64 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        p.arguments = ["-sk", path]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run(); p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return Int64(out.split(separator: "\t").first ?? "0") ?? 0
    }

    func scan(threshold: Int64 = 0) -> ScanResult {
        DiskScanner(rootPath: root.path, threshold: threshold).scanSync()
    }

    func testTotalsMatchDu() throws {
        let r = scan()
        let du = try duKilobytes(root.path)
        XCTAssertEqual(r.root.size / 1024, du, accuracy: 4, "scanner and du disagree")
        XCTAssertEqual(r.stats.totalSize, r.root.size, "category totals must add up to the tree total")
    }

    func testThresholdKeepsTotalsExact() throws {
        let full = scan()
        let folded = scan(threshold: 500_000)
        XCTAssertEqual(full.root.size, folded.root.size)
        XCTAssertEqual(folded.stats.totalSize, folded.root.size)
        XCTAssertNil(folded.root.descendant(atPath: root.path + "/Pictures/a.jpg"))
        XCTAssertNotNil(folded.root.descendant(atPath: root.path + "/Movies/trip.mp4"))
    }

    func testHardLinkCountedOnce() {
        let r = scan()
        let logical = r.stats.totalLogical
        let expected: Int64 = 6_000_000 + 1_200_000 + 400_000 + 250_000 + 120_000 + 2_000 + 900_000
        XCTAssertEqual(logical, expected)
    }

    func testCategories() {
        let r = scan()
        XCTAssertEqual(r.stats.category(.videos).count, 3)
        XCTAssertEqual(r.stats.category(.images).count, 1)
        XCTAssertEqual(r.stats.category(.documents).count, 1)
        XCTAssertEqual(r.stats.category(.developer).count, 1, "node_modules content is developer data")
        XCTAssertEqual(r.stats.category(.apps).count, 1, "an .app counts as one item")
        XCTAssertEqual(r.stats.extensions(.videos)["mp4"]?.count, 2)
        let index = ScanIndex(root: r.root)
        XCTAssertTrue(index.items.contains { $0.isPackage && $0.name == "Tools.app" })
        XCTAssertTrue(r.stats.emptyDirs.contains(root.path + "/Empty"))
    }

    func testDuplicates() {
        let r = scan()
        let index = ScanIndex(root: r.root)
        let groups = DuplicateFinder.find(in: index.items, minSize: 1, progress: { _, _ in }, isCancelled: { false })
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(Set(groups[0].files.map(\.name)), ["trip.mp4", "copy-of-trip.mp4"])
    }

    func testFailedReadIsNotTreatedAsEndOfFile() {
        struct ReadError: Error {}
        func hash(_ chunks: [Data?], size: Int64) -> String? {
            var it = chunks.makeIterator()
            return DuplicateFinder.fullHash(size: size, isCancelled: { false }) {
                guard let next = it.next() else { return nil } // end of file
                guard let data = next else { throw ReadError() }
                return data
            }
        }
        let a = Data(repeating: 1, count: 100), b = Data(repeating: 2, count: 100)
        XCTAssertNotNil(hash([a, b], size: 200))
        XCTAssertNotEqual(hash([a, b], size: 200), hash([a, a], size: 200))
        XCTAssertNil(hash([a, nil], size: 200), "read error partway through")
        XCTAssertNil(hash([a], size: 200), "file shorter than when it was scanned")
    }

    func testFilesChangedSinceScanAreNotDuplicates() throws {
        let index = ScanIndex(root: scan().root)
        for name in ["Movies/trip.mp4", "Docs/copy-of-trip.mp4"] {
            let h = try FileHandle(forWritingTo: root.appendingPathComponent(name))
            try h.truncate(atOffset: 1_000_000)
            try h.close()
        }
        let groups = DuplicateFinder.find(in: index.items, minSize: 1, progress: { _, _ in }, isCancelled: { false })
        XCTAssertTrue(groups.isEmpty)
    }

    func testRemoveKeepsTotalsConsistent() {
        let r = scan()
        let movies = r.root.descendant(atPath: root.path + "/Movies")!
        let before = r.root.size
        // clip.mov is hard-linked in Docs and counted in whichever folder is read first.
        let removed = movies.children.filter { $0.category == .videos }.count
        r.remove(movies)
        XCTAssertEqual(r.root.size, before - movies.size)
        XCTAssertEqual(r.stats.totalSize, r.root.size)
        XCTAssertEqual(r.stats.category(.videos).count, 3 - removed)
    }

    func testRescanSubtree() throws {
        let scanner = DiskScanner(rootPath: root.path, threshold: 0)
        let r = scanner.scanSync()
        let docs = r.root.descendant(atPath: root.path + "/Docs")!
        try FileManager.default.removeItem(at: root.appendingPathComponent("Docs/report.pdf"))
        let (fresh, stats) = try XCTUnwrap(scanner.scanSubtreeSync(docs.path))
        r.replace(docs, with: fresh, stats: stats)
        XCTAssertEqual(r.root.size / 1024, try duKilobytes(root.path), accuracy: 4)
        XCTAssertEqual(r.stats.category(.documents).count, 0)
    }

    func testCacheRoundTrip() throws {
        let r = scan()
        let back = try ScanCache.decode(try ScanCache.encode(r))
        XCTAssertEqual(back.root.size, r.root.size)
        XCTAssertEqual(back.stats.totalSize, r.stats.totalSize)
        XCTAssertEqual(ScanIndex(root: back.root).items.count, ScanIndex(root: r.root).items.count)
        XCTAssertEqual(back.root.descendant(atPath: root.path + "/Movies/trip.mp4")?.logicalSize, 3_000_000)
    }

    /// The bulk reader must report exactly what lstat does.
    func testBulkReaderMatchesLookups() throws {
        var paths = ["", "/Movies", "/Docs", "/proj", "/Empty"].map { root.path + $0 }
        try FileManager.default.createSymbolicLink(atPath: root.path + "/link", withDestinationPath: "Movies/trip.mp4")
        let many = root.path + "/many"
        try FileManager.default.createDirectory(atPath: many, withIntermediateDirectories: true)
        for i in 0..<3000 { try Data(count: i % 7).write(to: URL(fileURLWithPath: many + "/a rather long file name é \(i).txt")) }
        paths += [many, "/", "/usr/bin", "/Applications", "/System/Applications", "/System/Library/CoreServices"]
        if let extra = ProcessInfo.processInfo.environment["DISKLENS_COMPARE"] { paths += extra.split(separator: "\n").map(String.init) }
        for path in paths {
            func list(_ reader: (Int32, (String, stat?) -> Void) -> Void) -> [String: String] {
                var out: [String: String] = [:]
                let fd = open(path, O_RDONLY | O_DIRECTORY)
                guard fd >= 0 else { XCTFail("can't open \(path)"); return out }
                reader(fd) { name, st in
                    XCTAssertNil(out[name], "listed twice")
                    out[name] = st.map { "\($0.st_mode & S_IFMT) size=\($0.st_size) blocks=\($0.st_blocks) links=\($0.st_mode & S_IFMT == S_IFREG ? $0.st_nlink : 0) m=\($0.st_mtimespec.tv_sec) b=\($0.st_birthtimespec.tv_sec)" } ?? "unreadable"
                }
                return out
            }
            let bulk = list { DirectoryReader.read(fd: $0, body: $1, batch: {}) }
            let single = list { DirectoryReader.readOneByOne(fd: $0, body: $1, batch: {}) }
            XCTAssertEqual(bulk.count, single.count, path)
            let diff = single.filter { bulk[$0.key] != $0.value }
            XCTAssertTrue(diff.isEmpty, "\(path): \(diff.prefix(3).map { "\($0.key): \($0.value) vs \(bulk[$0.key] ?? "missing")" })")
            print("COMPARED \(single.count) entries in \(path)")
        }
    }

    /// A slow disk must not starve the rest of the app: the UI and async work keep running.
    @MainActor
    func testSlowDiskDoesNotStarveApp() async throws {
        for a in 0..<30 { for b in 0..<20 {
            try FileManager.default.createDirectory(atPath: root.path + "/slow/\(a)/\(b)", withIntermediateDirectories: true)
        } }
        let progress = ScanProgress()
        progress.readDelay = 0.05
        let scanner = DiskScanner(rootPath: root.path + "/slow", threshold: 0, progress: progress)
        let scan = Task.detached(priority: .userInitiated) { await scanner.scan() }
        let start = Date()
        var continuationTicks = 0, sleepTicks = 0
        let a = Task { @MainActor in
            while Date().timeIntervalSince(start) < 2 {
                await withCheckedContinuation { c in DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { c.resume() } }
                continuationTicks += 1
            }
        }
        let b = Task { @MainActor in
            while Date().timeIntervalSince(start) < 2 {
                try? await Task.sleep(for: .milliseconds(100))
                sleepTicks += 1
            }
        }
        await a.value; await b.value
        let dirs = progress.snapshot().dirs
        print("TICKS continuation=\(continuationTicks) sleep=\(sleepTicks) dirs=\(dirs) after \(Date().timeIntervalSince(start))s")
        progress.cancel()
        _ = await scan.value
        XCTAssertGreaterThan(continuationTicks, 14)
        XCTAssertGreaterThan(sleepTicks, 14)
        XCTAssertGreaterThan(dirs, 50)
    }

    /// Stops right after the root folder is listed, so every subfolder is unread.
    func partialScan() -> ScanResult {
        let progress = ScanProgress()
        progress.onRecord = { _ in progress.cancel() }
        return DiskScanner(rootPath: root.path, threshold: 512 * 1024, progress: progress).scanSync()
    }

    func testStoppedScanKeepsPartialTree() {
        let r = partialScan()
        XCTAssertTrue(r.wasCancelled)
        XCTAssertTrue(r.root.isIncomplete)
        XCTAssertEqual(Set(r.root.children.map(\.name)), ["Movies", "Pictures", "Docs", "proj", "Tools.app", "Empty"],
                       "unread folders must stay visible below the size threshold")
        XCTAssertTrue(r.root.children.allSatisfy(\.isIncomplete))
        XCTAssertEqual(r.stats.totalSize, r.root.size)
        XCTAssertTrue(r.stats.emptyDirs.isEmpty, "unread folders must not be listed as empty")
        XCTAssertFalse(scan().root.isIncomplete)
    }

    func testRescanningCompletesPartialScan() throws {
        let r = partialScan()
        let scanner = DiskScanner(rootPath: root.path, threshold: 512 * 1024)
        for node in r.root.children {
            XCTAssertTrue(r.root.isIncomplete)
            let (fresh, stats) = try XCTUnwrap(scanner.scanSubtreeSync(node.path))
            r.replace(node, with: fresh, stats: stats)
        }
        XCTAssertFalse(r.root.isIncomplete)
        XCTAssertEqual(r.root.size, scan().root.size)
        XCTAssertEqual(r.stats.totalSize, r.root.size)
    }

    func testRemovingUnreadFoldersClearsIncomplete() {
        let r = partialScan()
        for node in r.root.children { r.remove(node) }
        XCTAssertFalse(r.root.isIncomplete)
        XCTAssertEqual(r.stats.totalSize, r.root.size)
    }

    func testScanMeter() {
        var m = ScanMeter(window: 5)
        for t in 0...10 { m.update(items: t * 100, at: Double(t)) }
        XCTAssertEqual(m.rate, 100, accuracy: 0.001)
        XCTAssertEqual(m.idle, 0)
        for t in 11...20 { m.update(items: 1000, at: Double(t)) }
        XCTAssertEqual(m.rate, 0)
        XCTAssertEqual(m.idle, 10)
        XCTAssertNil(ScanMeter.fraction(measured: 5, used: 0))
        XCTAssertEqual(ScanMeter.fraction(measured: 50, used: 100), 0.5)
        XCTAssertEqual(ScanMeter.fraction(measured: 200, used: 100), 0.99)
    }

    func testScannedVolumeIsNotCountedAsAnotherVolume() {
        func volume(_ device: String, _ roles: [String]) -> [String: Any] {
            ["DeviceIdentifier": device, "Name": device, "Roles": roles, "CapacityInUse": 100]
        }
        let list: [String: Any] = ["Containers": [
            ["ContainerReference": "disk3", "Volumes": [volume("disk3s1", ["System"]), volume("disk3s2", ["Preboot"]), volume("disk3s5", ["Data"])]],
            ["ContainerReference": "disk9", "Volumes": [volume("disk9s1", []), volume("disk9s2", []), volume("disk9s3", ["Data"])]],
        ]]
        func others(_ container: String, _ device: String, startup: Bool) -> [String] {
            APFSInfo.volumes(info: ["APFSContainerReference": container, "DeviceIdentifier": device], list: list, isStartupDisk: startup)
                .filter { !$0.isScanned }.map(\.device)
        }
        // "/" is a snapshot (disk3s1s1) that covers the System and Data volumes.
        XCTAssertEqual(others("disk3", "disk3s1s1", startup: true), ["disk3s2"])
        // Another disk: only the scanned volume is covered, whatever roles the others have.
        XCTAssertEqual(others("disk9", "disk9s1", startup: false), ["disk9s2", "disk9s3"])
    }

    func testFormatting() {
        XCTAssertEqual(ByteFormat.string(1_500_000_000, binary: false), "1.50 GB")
        XCTAssertEqual(ByteFormat.string(1_073_741_824, binary: true), "1.00 GiB")
        XCTAssertEqual(ByteFormat.string(999, binary: false), "999 B")
        XCTAssertEqual(Categorizer.ext(of: "Movie.MP4"), "mp4")
        XCTAssertEqual(Categorizer.ext(of: ".zshrc"), "")
    }
}

/// Opt-in: DISKLENS_REAL_PATH=/some/folder swift test --filter RealScanTests
final class RealScanTests: XCTestCase {
    func testRealScan() throws {
        guard let path = ProcessInfo.processInfo.environment["DISKLENS_REAL_PATH"] else { throw XCTSkip("set DISKLENS_REAL_PATH") }
        let start = Date()
        let r = DiskScanner(rootPath: path, threshold: 512 * 1024).scanSync()
        let idx = ScanIndex(root: r.root)
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        print("REAL path=\(path) size=\(r.root.size) logical=\(r.root.logicalSize) files=\(r.stats.fileCount) dirs=\(r.stats.dirCount) items=\(idx.items.count) folders=\(idx.folders.count) unreadable=\(r.stats.inaccessibleCount) secs=\(String(format: "%.1f", Date().timeIntervalSince(start))) maxRSS_MB=\(usage.ru_maxrss / 1_048_576)")
        for c in FileCategory.allCases where r.stats.category(c).size > 0 {
            print("REAL  \(c.title): \(ByteFormat.string(r.stats.category(c).size, binary: false)) (\(r.stats.category(c).count) items)")
        }
        XCTAssertEqual(r.stats.totalSize, r.root.size)
    }
}

final class CachedAnalysisTests: XCTestCase {
    /// Opt-in: DISKLENS_CACHE_ROOT=/ swift test --filter CachedAnalysisTests
    func testCleanupOnCachedScan() throws {
        guard let root = ProcessInfo.processInfo.environment["DISKLENS_CACHE_ROOT"] else { throw XCTSkip("set DISKLENS_CACHE_ROOT") }
        let r = try XCTUnwrap(ScanCache.load(root: root))
        let idx = ScanIndex(root: r.root)
        let out = CleanupAnalyzer.analyze(root: r.root, index: idx, options: .init())
        for s in out {
            print("CLEAN \(s.id): \(ByteFormat.string(s.total, binary: false)) in \(s.items.count) — top: \(s.items.prefix(3).map { "\($0.path) \(ByteFormat.string($0.size, binary: false))" })")
        }
    }
}
