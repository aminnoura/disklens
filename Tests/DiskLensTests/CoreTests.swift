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
            try Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* Int(seed) &+ Int(seed)) }).write(to: u)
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

    func testRemoveKeepsTotalsConsistent() {
        let r = scan()
        let movies = r.root.descendant(atPath: root.path + "/Movies")!
        let before = r.root.size
        r.remove(movies)
        XCTAssertEqual(r.root.size, before - movies.size)
        XCTAssertEqual(r.stats.totalSize, r.root.size)
        XCTAssertEqual(r.stats.category(.videos).count, 1)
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
