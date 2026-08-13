import XCTest
@testable import DiskUsage

final class ScannerTests: XCTestCase {

    private var fixture: URL!

    override func setUpWithError() throws {
        fixture = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("DiskUsageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: fixture)
    }

    // MARK: Helpers

    @discardableResult
    private func writeFile(_ name: String, bytes: Int, in directory: URL? = nil) throws -> URL {
        let url = (directory ?? fixture).appendingPathComponent(name)
        try Data(repeating: 0xAB, count: bytes).write(to: url)
        return url
    }

    private func makeDirectory(_ name: String) throws -> URL {
        let url = fixture.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func scan(_ url: URL? = nil, options: ScanOptions = ScanOptions()) async throws -> ScanResult {
        var options = options
        options.includeDataVolumeResidue = false
        return try await DirectoryScanner.scan(root: url ?? fixture, options: options)
    }

    private func child(_ name: String, of node: FileNode) throws -> FileNode {
        try XCTUnwrap(node.children.first { $0.name == name }, "missing child \(name)")
    }

    // MARK: Tests

    func testCountsFilesAndAggregatesSizes() async throws {
        try writeFile("a.bin", bytes: 40_000)
        try writeFile("b.bin", bytes: 60_000)
        let sub = try makeDirectory("sub")
        try writeFile("c.bin", bytes: 20_000, in: sub)

        let result = try await scan()

        XCTAssertEqual(result.fileCount, 3)
        XCTAssertEqual(result.directoryCount, 2, "root plus sub")
        // Allocated size rounds up to block size, so assert bounds rather than equality.
        XCTAssertGreaterThanOrEqual(result.totalBytes, 120_000)
        XCTAssertLessThan(result.totalBytes, 200_000)

        let subNode = try child("sub", of: result.root)
        XCTAssertGreaterThanOrEqual(subNode.size, 20_000)
        XCTAssertEqual(subNode.fileCount, 1)
    }

    func testChildrenAreSortedBySizeDescending() async throws {
        try writeFile("small.bin", bytes: 1_000)
        try writeFile("large.bin", bytes: 500_000)
        try writeFile("medium.bin", bytes: 50_000)

        let root = try await scan().root
        let sizes = root.children.map(\.size)
        XCTAssertEqual(sizes, sizes.sorted(by: >))
        XCTAssertEqual(root.children.first?.name, "large.bin")
    }

    func testParentSizeEqualsSumOfChildren() async throws {
        for index in 0..<5 { try writeFile("f\(index).bin", bytes: 10_000 * (index + 1)) }
        let deep = try makeDirectory("deep")
        try writeFile("inner.bin", bytes: 30_000, in: deep)

        let root = try await scan().root
        try root.forEachNode { node in
            guard node.isDirectoryLike, !node.children.isEmpty else { return }
            let childSum = node.children.reduce(UInt64(0)) { $0 + $1.size }
            XCTAssertGreaterThanOrEqual(
                node.size, childSum, "\(node.name) is smaller than its children")
        }
    }

    func testHardlinksAreCountedOnce() async throws {
        let original = try writeFile("original.bin", bytes: 200_000)
        let link = fixture.appendingPathComponent("link.bin")
        try FileManager.default.linkItem(at: original, to: link)

        let result = try await scan()

        XCTAssertEqual(result.hardlinkDuplicatesSkipped, 1)
        XCTAssertGreaterThanOrEqual(result.hardlinkBytesSkipped, 200_000)
        XCTAssertEqual(result.fileCount, 1, "the second link must not be billed again")
        XCTAssertLessThan(result.totalBytes, 300_000, "200 KB counted once, not twice")
        XCTAssertEqual(result.root.children.count, 1)
    }

    /// A compressed file reports zero allocated bytes because its payload lives
    /// in an extended attribute. Its duplicates must still be tallied.
    func testZeroAllocationHardlinkDuplicatesAreStillCounted() async throws {
        let empty = fixture.appendingPathComponent("empty.bin")
        try Data().write(to: empty)
        try FileManager.default.linkItem(
            at: empty, to: fixture.appendingPathComponent("empty-link.bin"))

        let result = try await scan()

        XCTAssertEqual(result.hardlinkDuplicatesSkipped, 1)
        XCTAssertEqual(result.fileCount, 1)
    }

    func testSymlinksAreNotFollowed() async throws {
        let target = try makeDirectory("target")
        try writeFile("big.bin", bytes: 400_000, in: target)
        let link = fixture.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let result = try await scan()

        let linkNode = try child("link", of: result.root)
        XCTAssertEqual(linkNode.kind, .symlink)
        XCTAssertTrue(linkNode.children.isEmpty)
        XCTAssertLessThan(linkNode.size, 4_096, "the link itself, not the 400 KB it points at")

        // The link counts as an entry — that is what "count the link, not its
        // target" means — but its target's bytes are billed exactly once.
        XCTAssertEqual(result.fileCount, 2, "big.bin and the symlink entry")
        XCTAssertLessThan(result.totalBytes, 500_000, "target content counted twice")
    }

    func testSparseFileUsesAllocatedSizeNotLogicalSize() async throws {
        let path = fixture.appendingPathComponent("sparse.bin").path
        let descriptor = open(path, O_CREAT | O_RDWR, 0o644)
        try XCTSkipIf(descriptor < 0, "could not create sparse file")
        // 512 MB logical, one byte written at the end: allocation stays tiny.
        ftruncate(descriptor, 512 * 1024 * 1024)
        close(descriptor)

        let result = try await scan()
        XCTAssertLessThan(
            result.totalBytes, 16 * 1024 * 1024,
            "sparse file billed at logical size instead of allocated size")
    }

    func testBundlesAreMarkedAndRetainContents() async throws {
        let app = fixture.appendingPathComponent("Sample.app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 90_000).write(to: macOS.appendingPathComponent("Sample"))

        let root = try await scan().root
        let bundle = try child("Sample.app", of: root)

        XCTAssertEqual(bundle.kind, .bundle)
        XCTAssertGreaterThanOrEqual(bundle.size, 90_000)
        XCTAssertFalse(bundle.children.isEmpty, "contents retained so the preference can toggle live")
    }

    func testDropBundleContentsKeepsSizeButRemovesChildren() async throws {
        let app = fixture.appendingPathComponent("Sample.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 70_000).write(to: app.appendingPathComponent("payload"))

        var options = ScanOptions()
        options.dropBundleContents = true
        let root = try await scan(options: options).root
        let bundle = try child("Sample.app", of: root)

        XCTAssertTrue(bundle.children.isEmpty)
        XCTAssertGreaterThanOrEqual(bundle.size, 70_000)
        XCTAssertEqual(bundle.fileCount, 1)
    }

    func testUnreadableDirectoryIsRecordedAndScanContinues() async throws {
        let locked = try makeDirectory("locked")
        try writeFile("hidden.bin", bytes: 10_000, in: locked)
        try writeFile("visible.bin", bytes: 80_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        }
        try XCTSkipIf(getuid() == 0, "root bypasses permission checks")

        let result = try await scan()

        XCTAssertEqual(result.unreadableCount, 1)
        XCTAssertTrue(result.unreadablePaths.contains(locked.path))
        let lockedNode = try child("locked", of: result.root)
        XCTAssertTrue(lockedNode.flags.contains(.unreadable))
        XCTAssertGreaterThanOrEqual(try child("visible.bin", of: result.root).size, 80_000)
    }

    func testDeepTreeAssemblesCorrectly() async throws {
        var current = fixture!
        for level in 0..<40 {
            current = current.appendingPathComponent("level\(level)")
            try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 1_000).write(to: current.appendingPathComponent("f.bin"))
        }

        let result = try await scan()
        XCTAssertEqual(result.fileCount, 40)
        XCTAssertEqual(result.directoryCount, 41)

        var node = result.root
        for level in 0..<40 {
            node = try child("level\(level)", of: node)
        }
        XCTAssertEqual(node.fileCount, 1)
    }

    func testWideDirectoryExceedsSingleSyscallBatch() async throws {
        // Enough entries to force several getattrlistbulk round trips.
        for index in 0..<3_000 { try writeFile("file\(index).bin", bytes: 64) }
        let result = try await scan()
        XCTAssertEqual(result.fileCount, 3_000)
        XCTAssertEqual(result.root.children.count, 3_000)
    }

    func testProgressIsReportedAndThrottled() async throws {
        for index in 0..<400 { try writeFile("p\(index).bin", bytes: 2_000) }

        var updates = 0
        var lastFiles = 0
        var options = ScanOptions()
        options.includeDataVolumeResidue = false
        options.progressInterval = 0.02

        for try await event in DirectoryScanner.events(root: fixture, options: options) {
            switch event {
            case .progress(let progress):
                updates += 1
                XCTAssertGreaterThanOrEqual(progress.filesScanned, lastFiles, "progress went backwards")
                lastFiles = progress.filesScanned
            case .finished(let result):
                XCTAssertEqual(result.fileCount, 400)
            }
        }
        XCTAssertLessThan(updates, 200, "progress should be throttled, not per-file")
    }

    /// Smoke test: cancelling must terminate promptly and cleanly. Asserting
    /// that it stops *partway* would be timing-dependent and flaky on a fixture
    /// this small, so we only require that it neither hangs nor traps.
    func testCancellationTerminatesCleanly() async throws {
        for index in 0..<200 { try writeFile("c\(index).bin", bytes: 1_000) }

        let root = fixture!
        var options = ScanOptions()
        options.includeDataVolumeResidue = false

        let task = Task.detached { try await DirectoryScanner.scan(root: root, options: options) }
        task.cancel()

        do {
            let result = try await task.value
            XCTAssertLessThanOrEqual(result.fileCount, 200)
        } catch is CancellationError {
            // Expected when cancellation lands before the pass completes.
        }
    }

    /// Dropping out of the event stream must tear the workers down rather than
    /// leaving them running behind a dead continuation.
    func testAbandoningTheStreamStopsTheScan() async throws {
        for index in 0..<200 { try writeFile("s\(index).bin", bytes: 1_000) }

        var options = ScanOptions()
        options.includeDataVolumeResidue = false
        options.progressInterval = 0.01

        var eventsSeen = 0
        for try await _ in DirectoryScanner.events(root: fixture, options: options) {
            eventsSeen += 1
            break
        }

        // Reaching here at all is the assertion: `break` runs `onTermination`,
        // which cancels the engine and joins the worker threads. If teardown
        // deadlocked, the test would time out rather than fail.
        XCTAssertGreaterThan(eventsSeen, 0)
    }

    func testEmptyDirectoryProducesEmptyRoot() async throws {
        let result = try await scan()
        XCTAssertEqual(result.fileCount, 0)
        XCTAssertTrue(result.root.children.isEmpty)
    }

    func testPruningDropsFilelessShellsAndSubtractsTheirBytes() throws {
        // Shape the residue pass produces: a firmlink shell with only its own
        // directory metadata, beside a directory holding real content.
        let shell = FileNode(name: "Users", size: 320, kind: .directory)
        let real = FileNode(name: "macOS Install Data", size: 3_000, kind: .directory,
                            fileCount: 4,
                            children: [FileNode(name: "payload", size: 3_000,
                                                kind: .file, fileCount: 4)])
        let data = FileNode(name: "Data", size: 3_320, kind: .directory,
                            fileCount: 4, children: [shell, real])

        let pruned = try XCTUnwrap(TreeSurgery.pruningEmptySubtrees(data))

        XCTAssertEqual(pruned.children.map(\.name), ["macOS Install Data"])
        XCTAssertEqual(pruned.size, 3_000, "the shell's bytes must be subtracted, not stranded")
    }

    func testPruningKeepsDirectoriesThatContainFiles() throws {
        let node = FileNode(name: "keep", size: 10, kind: .directory, fileCount: 1,
                            children: [FileNode(name: "f", size: 10, kind: .file, fileCount: 1)])
        XCTAssertNotNil(TreeSurgery.pruningEmptySubtrees(node))
    }

    func testGraftReplacesNodeAndFixesAncestorTotals() throws {
        let leaf = FileNode(name: "Data", size: 0, kind: .directory, flags: [.mountPoint])
        let volumes = FileNode(name: "Volumes", size: 0, kind: .directory, children: [leaf])
        let system = FileNode(name: "System", size: 100, kind: .directory,
                              fileCount: 1, children: [volumes])
        let root = FileNode(name: "/", size: 100, kind: .directory,
                            fileCount: 1, children: [system])

        let residue = FileNode(name: "Data", size: 5_000, kind: .directory, fileCount: 12)
        let grafted = TreeSurgery.graft(residue, at: ["System", "Volumes", "Data"], into: root)

        XCTAssertEqual(grafted.size, 5_100)
        XCTAssertEqual(grafted.fileCount, 13)
        let data = try child("Data", of: try child("Volumes", of: try child("System", of: grafted)))
        XCTAssertEqual(data.size, 5_000)
    }
}

final class FirmlinkTests: XCTestCase {

    func testParsesTheTableFormat() throws {
        let path = NSTemporaryDirectory() + "/firmlinks-\(UUID().uuidString)"
        try "/Users\tUsers\n/usr/local\tusr/local\n/System/Library/Caches\tSystem/Library/Caches\n"
            .write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }

        let targets = Firmlinks.targets(contentsOf: path)
        XCTAssertEqual(targets, ["Users", "usr/local", "System/Library/Caches"])
    }

    func testMissingTableDegradesToEmptySetRatherThanFailing() {
        XCTAssertTrue(Firmlinks.targets(contentsOf: "/nonexistent/firmlinks").isEmpty)
    }

    func testRelativePathStripsTheDataVolumePrefix() {
        XCTAssertEqual(Firmlinks.dataRelativePath(of: "/System/Volumes/Data/usr/local"), "usr/local")
        XCTAssertEqual(Firmlinks.dataRelativePath(of: "/System/Volumes/Data/Users"), "Users")
        XCTAssertNil(Firmlinks.dataRelativePath(of: "/System/Volumes/Data"))
        XCTAssertNil(Firmlinks.dataRelativePath(of: "/Users"))
    }

    /// The real table must at minimum name the big writable directories,
    /// otherwise the residue pass would double-count them.
    func testSystemTableCoversTheMajorFirmlinks() throws {
        let targets = Firmlinks.targets()
        try XCTSkipIf(targets.isEmpty, "no firmlink table on this system")
        for expected in ["Users", "Library", "Applications", "private", "opt"] {
            XCTAssertTrue(targets.contains(expected), "firmlink table is missing \(expected)")
        }
    }
}
