import XCTest
import CoreServices
@testable import DiskLensCore

/// Partial updates must always end up with the same numbers as a full scan.
final class UpdateTests: XCTestCase {
    var root: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("disklens-update-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    func write(_ rel: String, _ bytes: Int) throws {
        let u = root.appendingPathComponent(rel)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: u)
    }

    func makeTree() throws {
        for (path, size) in [("Movies/a.mp4", 900_000), ("Movies/2020/b.mov", 700_000), ("Docs/x.pdf", 30_000), ("Docs/deep/er/y.txt", 5_000),
                             ("Docs/big.pdf", 300_000), ("Pics/p1.jpg", 90_000), ("Pics/p2.jpg", 120_000), ("proj/node_modules/m/i.js", 150_000),
                             ("proj/src/main.swift", 3_000), ("Tool.app/Contents/MacOS/tool", 400_000), ("Tool.app/Contents/Resources/r.car", 200_000),
                             ("Tiny.app/Contents/t", 2_000), ("Library/Caches/c/data", 250_000), ("a/b/c/d/e/f/g.zip", 210_000), ("a/b/c/s.txt", 10)] {
            try write(path, size)
        }
        try fm.createDirectory(at: root.appendingPathComponent("Empty/inner"), withIntermediateDirectories: true)
    }

    func fullScan(_ threshold: Int64) -> ScanResult { DiskScanner(rootPath: root.path, threshold: threshold).scanSync() }

    func refresh(_ r: ScanResult, _ scanner: DiskScanner, _ paths: Set<String>) async -> TreeChanges {
        r.apply(await scanner.refresh(r.folders(holding: paths).map(r.refreshRequest(for:))))
    }

    func assertSame(_ r: ScanResult, _ full: ScanResult, _ note: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(r.root.size, full.root.size, "size \(note)", file: file, line: line)
        XCTAssertEqual(r.root.logicalSize, full.root.logicalSize, "logical \(note)", file: file, line: line)
        XCTAssertEqual(r.root.fileCount, full.root.fileCount, "files \(note)", file: file, line: line)
        XCTAssertEqual(r.root.dirCount, full.root.dirCount, "folders \(note)", file: file, line: line)
        XCTAssertEqual(r.stats.fileCount, full.stats.fileCount, "stat files \(note)", file: file, line: line)
        XCTAssertEqual(r.stats.dirCount, full.stats.dirCount, "stat folders \(note)", file: file, line: line)
        XCTAssertEqual(r.stats.byCategory, full.stats.byCategory, "categories \(note)", file: file, line: line)
        XCTAssertEqual(r.stats.byExt, full.stats.byExt, "file types \(note)", file: file, line: line)
        XCTAssertEqual(r.stats.byAge, full.stats.byAge, "ages \(note)", file: file, line: line)
        XCTAssertEqual(r.stats.emptyDirs.sorted(), full.stats.emptyDirs.sorted(), "empty folders \(note)", file: file, line: line)
        XCTAssertEqual(r.stats.totalSize, r.root.size, "sum \(note)", file: file, line: line)
        // Every folder adds up.
        var stack = [r.root]
        while let n = stack.popLast() {
            XCTAssertGreaterThanOrEqual(n.ownSize, 0, "\(n.path) \(note)", file: file, line: line)
            for c in n.children { XCTAssertTrue(c.parent === n, note, file: file, line: line) }
            stack += n.children
        }
    }

    func assertSame(_ a: ScanIndex, _ b: ScanIndex, _ note: String) {
        XCTAssertEqual(a.items.map(\.path).sorted(), b.items.map(\.path).sorted(), "items \(note)")
        XCTAssertEqual(a.folders.map(\.path).sorted(), b.folders.map(\.path).sorted(), "folders \(note)")
        XCTAssertEqual(a.byCategory.mapValues { Set($0) }, b.byCategory.mapValues { Set($0) }, "by category \(note)")
        for list in [a.items, a.folders] + Array(a.byCategory.values) {
            XCTAssertTrue(zip(list, list.dropFirst()).allSatisfy { $0.size >= $1.size }, "order \(note)")
        }
    }

    func testRandomChangesMatchFullScan() async throws {
        var steps = 0
        for (seed, threshold) in [(1, Int64(0)), (2, 100_000), (3, 100_000), (4, 400_000), (5, 100_000), (6, 100_000), (7, 0), (8, 5_000)] {
            try? fm.removeItem(at: root)
            try makeTree()
            var rng = Random(seed: UInt64(seed))
            var r = fullScan(threshold)
            var scanner = DiskScanner(updating: r)
            var index = ScanIndex(root: r.root)
            for step in 0..<60 {
                var changed = Set<String>()
                for _ in 0..<Int.random(in: 1...4, using: &rng) { try randomChange(&rng, &changed) }
                index = index.applying(await refresh(r, scanner, changed), root: r.root)
                let note = "seed \(seed) step \(step)"
                assertSame(r, fullScan(threshold), note)
                assertSame(index, ScanIndex(root: r.root), note)
                if step == 30 { // carry on from the saved copy
                    r = try ScanCache.decode(try ScanCache.encode(r))
                    scanner = DiskScanner(updating: r)
                    index = ScanIndex(root: r.root)
                }
                steps += 1
                if (testRun?.totalFailureCount ?? 0) > 0 { return }
            }
        }
        XCTAssertEqual(steps, 480)
    }

    /// Makes one change and notes the folders the system would report.
    func randomChange(_ rng: inout Random, _ changed: inout Set<String>) throws {
        var dirs = [root.path], files: [String] = []
        for case let u as URL in fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])! {
            let p = root.path + u.path.dropFirst(u.path.range(of: root.lastPathComponent)!.upperBound.utf16Offset(in: u.path))
            if try u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory! { dirs.append(p) } else { files.append(p) }
        }
        func parent(_ p: String) -> String { (p as NSString).deletingLastPathComponent }
        let dir = dirs.randomElement(using: &rng)!
        let new = dir + "/n\(Int.random(in: 0..<100_000, using: &rng))"
        switch Int.random(in: 0..<8, using: &rng) {
        case 0, 1:
            let ext = ["mp4", "jpg", "txt", "zip", ""].randomElement(using: &rng)!
            try Data(count: [10, 5_000, 150_000, 500_000].randomElement(using: &rng)!).write(to: URL(fileURLWithPath: new + (ext.isEmpty ? "" : "." + ext)))
            changed.insert(dir)
        case 2:
            guard let f = files.randomElement(using: &rng) else { return }
            try fm.removeItem(atPath: f); changed.insert(parent(f))
        case 3:
            guard let f = files.randomElement(using: &rng) else { return }
            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: f))
            try h.truncate(atOffset: UInt64(Int.random(in: 0..<600_000, using: &rng))); try h.close(); changed.insert(parent(f))
        case 4:
            try fm.createDirectory(atPath: new + ["", ".app", "/x/y"].randomElement(using: &rng)!, withIntermediateDirectories: true); changed.insert(dir)
        case 5:
            guard dirs.count > 6, let d = dirs.dropFirst().randomElement(using: &rng) else { return }
            try fm.removeItem(atPath: d); changed.insert(parent(d))
        case 6:
            guard let d = dirs.dropFirst().randomElement(using: &rng), dir != d, !dir.hasPrefix(d + "/") else { return }
            try fm.moveItem(atPath: d, toPath: new); changed.formUnion([parent(d), dir])
        default:
            guard let d = dirs.dropFirst().randomElement(using: &rng), !dir.hasPrefix(d) else { return }
            try fm.copyItem(atPath: d, toPath: new); changed.insert(dir)
        }
    }

    /// A folder that took another one's name must be read, not reused.
    func testReplacedFolderIsReadAgain() async throws {
        try write("X/one.bin", 500_000)
        try write("Y/two.bin", 800_000)
        let r = fullScan(0)
        try fm.removeItem(at: root.appendingPathComponent("X"))
        try fm.moveItem(at: root.appendingPathComponent("Y"), to: root.appendingPathComponent("X"))
        _ = await refresh(r, DiskScanner(updating: r), [root.path])
        assertSame(r, fullScan(0), "")
        XCTAssertNotNil(r.root.descendant(atPath: root.path + "/X/two.bin"))
    }

    func testUnchangedFolderKeepsItsNodes() async throws {
        try makeTree()
        let r = fullScan(0)
        let file = r.root.descendant(atPath: root.path + "/Movies/a.mp4")!
        let none = await refresh(r, DiskScanner(updating: r), [root.path + "/Movies"])
        XCTAssertTrue(none.isEmpty)
        try write("Movies/new.mp4", 1000)
        let some = await refresh(r, DiskScanner(updating: r), [root.path + "/Movies"])
        XCTAssertEqual(some.added.map(\.name), ["new.mp4"])
        XCTAssertTrue(r.root.descendant(atPath: root.path + "/Movies/a.mp4") === file)
    }

    func testRemovingItemsMatchesFullScan() throws {
        try makeTree()
        let r = fullScan(0)
        for path in ["Movies/a.mp4", "Docs/deep", "Tiny.app", "Tool.app/Contents/Resources/r.car", "a/b"] {
            r.remove(try XCTUnwrap(r.root.descendant(atPath: root.path + "/" + path)))
            try fm.removeItem(at: root.appendingPathComponent(path))
            let full = fullScan(0)
            XCTAssertEqual(r.root.fileCount, full.root.fileCount, path)
            XCTAssertEqual(r.root.dirCount, full.root.dirCount, path)
            XCTAssertEqual(r.stats.fileCount, full.stats.fileCount, path)
            XCTAssertEqual(r.stats.byCategory, full.stats.byCategory, path)
            XCTAssertEqual(r.stats.byExt, full.stats.byExt, path)
        }
    }

    func testHardLinksAreStillCountedOnce() async throws {
        try write("one/f.bin", 600_000)
        try write("two/other.bin", 50_000)
        try fm.linkItem(at: root.appendingPathComponent("one/f.bin"), to: root.appendingPathComponent("two/link.bin"))
        var r = fullScan(0)
        r = try ScanCache.decode(try ScanCache.encode(r))
        try write("one/n1", 1); try write("two/n2", 1)
        _ = await refresh(r, DiskScanner(updating: r), [root.path + "/one", root.path + "/two"])
        assertSame(r, fullScan(0), "both links")
        for dir in ["one/f.bin", "two/link.bin"] where r.root.descendant(atPath: root.path + "/" + dir) != nil {
            try fm.removeItem(at: root.appendingPathComponent(dir)) // the link that was counted
            _ = await refresh(r, DiskScanner(updating: r), [root.path + "/one", root.path + "/two"])
            break
        }
        assertSame(r, fullScan(0), "one link")
    }

    @MainActor
    func testScanInPartsMatchesFullScan() async throws {
        try makeTree()
        for i in 0..<40 { try write("wide/\(i)/x/y/z/w/file.mp4", 4_000 * i) }
        for threshold in [Int64(0), 100_000, 1_000_000] {
            let scanner = DiskScanner(rootPath: root.path, threshold: threshold)
            var result: ScanResult!, index: ScanIndex!
            await scanner.scanInParts(begin: { r in
                XCTAssertTrue(r.root.isIncomplete)
                XCTAssertEqual(r.stats.totalSize, r.root.size)
                XCTAssertNotNil(r.root.descendant(atPath: self.root.path + "/Movies"), "top folders show right away")
                result = r; index = ScanIndex(root: r.root)
            }, add: { parts in
                index = index.applying(result.add(parts), root: result.root)
                XCTAssertEqual(result.stats.totalSize, result.root.size)
            })
            assertSame(index, ScanIndex(root: result.root), "parts \(threshold)")
            result.finish(scannedBy: scanner)
            let full = fullScan(threshold)
            XCTAssertFalse(result.root.isIncomplete)
            assertSame(result, full, "parts \(threshold)")
            XCTAssertEqual(Set(ScanIndex(root: result.root).folders.map(\.path)), Set(ScanIndex(root: full.root).folders.map(\.path)))
            try write("wide/3/x/new.mp4", 200_000)
            _ = await refresh(result, DiskScanner(updating: result), [root.path + "/wide/3/x"])
            assertSame(result, fullScan(threshold), "refresh after parts \(threshold)")
        }
    }

    func testWatcherReportsPastAndNewChanges() async throws {
        try makeTree()
        // Give the system a moment to log the setup before taking the position.
        try await Task.sleep(for: .seconds(1.5))
        let r = fullScan(0)
        let checkpoint = try XCTUnwrap(r.checkpoint)
        XCTAssertEqual(checkpoint.coverage(for: root.path), .complete)
        try write("Docs/while-closed.pdf", 70_000)
        try await Task.sleep(for: .seconds(1.5))

        let box = BatchBox()
        let watcher = try XCTUnwrap(ChangeWatcher(root: root.path, since: checkpoint.eventID) { box.add($0) })
        try await box.wait { $0.isCaughtUp }
        let past = box.take()
        XCTAssertFalse(past.isLost)
        XCTAssertTrue(past.folders.contains(root.path + "/Docs"), "\(past.folders)")
        let scanner = DiskScanner(updating: r)
        _ = await refresh(r, scanner, past.folders)
        assertSame(r, fullScan(0), "past")

        try fm.moveItem(at: root.appendingPathComponent("Movies/2020"), to: root.appendingPathComponent("Pics/2020"))
        try await box.wait { $0.folders.contains(self.root.path + "/Pics") && $0.folders.contains(self.root.path + "/Movies") }
        _ = await refresh(r, scanner, box.take().folders)
        assertSame(r, fullScan(0), "live")
        watcher.stop()
        var other = checkpoint
        other.log = "another disk"
        other.unexplained = 0
        XCTAssertEqual(other.coverage(for: root.path), .none, "a lost log on a Mac disk needs a new scan")
        other = checkpoint
        other.volume = "another disk"
        XCTAssertEqual(other.coverage(for: root.path), .none)
    }

    func testReportedPathsAreTranslated() throws {
        let w = try XCTUnwrap(ChangeWatcher(root: "/", since: FSEventsGetCurrentEventId()) { _ in })
        XCTAssertEqual(w.localPath("/Users/x/"), "/Users/x")
        XCTAssertEqual(w.localPath("/System/Volumes/Data/Users/x/"), "/Users/x")
        XCTAssertEqual(w.localPath("/"), "/")
        XCTAssertNil(w.localPath("/Volumes/Other/file/"))
        XCTAssertNil(w.localPath("/System/Volumes/VM/"))
    }
}

final class BatchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var batch = ChangeWatcher.Batch()
    func add(_ b: ChangeWatcher.Batch) { lock.lock(); batch.merge(b); lock.unlock() }
    func peek() -> ChangeWatcher.Batch { lock.lock(); defer { lock.unlock() }; return batch }
    func take() -> ChangeWatcher.Batch { lock.lock(); defer { lock.unlock() }; let b = batch; batch = .init(); return b }
    func wait(_ done: (ChangeWatcher.Batch) -> Bool) async throws {
        for _ in 0..<100 { if done(peek()) { return }; try await Task.sleep(for: .milliseconds(100)) }
        XCTFail("no such change was reported: \(peek())")
    }
}

/// Repeatable random numbers (SplitMix64).
struct Random: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
