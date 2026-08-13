import XCTest
@testable import DiskUsage

final class TreeFilterTests: XCTestCase {

    private func file(_ name: String, _ size: UInt64) -> FileNode {
        FileNode(name: name, size: size, kind: .file, fileCount: 1)
    }

    private func dir(_ name: String, _ children: [FileNode]) -> FileNode {
        let sorted = children.sorted { $0.size > $1.size }
        return FileNode(name: name, size: sorted.reduce(0) { $0 + $1.size },
                        kind: .directory, fileCount: sorted.reduce(0) { $0 + $1.fileCount },
                        children: sorted)
    }

    private var tree: FileNode {
        dir("root", [
            dir("Photos", [file("beach.png", 5_000_000), file("notes.txt", 400)]),
            dir("Installers", [file("app.dmg", 2_000_000_000), file("tool.dmg", 30_000_000)]),
            dir("Tiny", [file("a.log", 100), file("b.log", 200)]),
        ])
    }

    private func names(_ node: FileNode?) -> [String] {
        (node?.children ?? []).map(\.name).sorted()
    }

    func testInactiveCriteriaReturnTheTreeUnchanged() {
        let filtered = TreeFilter.apply(TreeFilter.Criteria(), to: tree)
        XCTAssertEqual(filtered?.size, tree.size)
        XCTAssertEqual(names(filtered), names(tree))
    }

    func testExtensionQueryMatchesOnlyThatExtension() {
        for query in [".dmg", "*.dmg"] {
            let filtered = TreeFilter.apply(TreeFilter.Criteria(text: query), to: tree)
            XCTAssertEqual(names(filtered), ["Installers"], "query \(query)")
            XCTAssertEqual(filtered?.fileCount, 2)
            XCTAssertEqual(filtered?.size, 2_030_000_000)
        }
    }

    func testSubstringQueryMatchesNames() {
        let filtered = TreeFilter.apply(TreeFilter.Criteria(text: "beach"), to: tree)
        XCTAssertEqual(names(filtered), ["Photos"])
        XCTAssertEqual(filtered?.fileCount, 1)
    }

    func testSubstringIsCaseInsensitive() {
        XCTAssertEqual(names(TreeFilter.apply(TreeFilter.Criteria(text: "BEACH"), to: tree)),
                       ["Photos"])
    }

    /// A bare substring would also match `png-tools`; the dotted form must not.
    func testExtensionQueryDoesNotMatchSubstrings() {
        let awkward = dir("root", [file("dmg-notes.txt", 900), file("real.dmg", 900)])
        let filtered = TreeFilter.apply(TreeFilter.Criteria(text: ".dmg"), to: awkward)
        XCTAssertEqual(names(filtered), ["real.dmg"])
    }

    func testMatchingDirectoryKeepsItsWholeSubtree() {
        let filtered = TreeFilter.apply(TreeFilter.Criteria(text: "Photos"), to: tree)
        let photos = filtered?.children.first { $0.name == "Photos" }
        XCTAssertEqual(photos?.children.count, 2, "a named folder shows all of its contents")
        XCTAssertEqual(photos?.size, 5_000_400)
    }

    func testSizeThresholdDropsSmallItems() {
        let filtered = TreeFilter.apply(TreeFilter.Criteria(minimumSize: 1_000_000), to: tree)
        XCTAssertEqual(names(filtered), ["Installers", "Photos"])
        XCTAssertEqual(filtered?.fileCount, 3, "beach.png plus the two dmgs")
    }

    /// Regression: a size-only filter treated every directory as a name match,
    /// so folders whose contents were all filtered out survived as zero-byte
    /// shells and cluttered both the map and the sidebar.
    func testSizeThresholdLeavesNoEmptyDirectoryShells() {
        let filtered = TreeFilter.apply(TreeFilter.Criteria(minimumSize: 1_000_000), to: tree)
        XCTAssertFalse(names(filtered).contains("Tiny"))
        for child in filtered?.children ?? [] {
            XCTAssertGreaterThan(child.size, 0, "\(child.name) survived with no bytes")
        }
    }

    func testSizesAreRewrittenToWhatSurvives() {
        let filtered = TreeFilter.apply(TreeFilter.Criteria(minimumSize: 100_000_000), to: tree)
        // Only app.dmg clears 100 MB.
        XCTAssertEqual(filtered?.size, 2_000_000_000)
        XCTAssertEqual(filtered?.fileCount, 1)
    }

    func testCombinedTextAndSizeCriteria() {
        let filtered = TreeFilter.apply(
            TreeFilter.Criteria(minimumSize: 100_000_000, text: ".dmg"), to: tree)
        XCTAssertEqual(filtered?.fileCount, 1)
        XCTAssertEqual(filtered?.size, 2_000_000_000)
    }

    func testNoMatchesReturnsNil() {
        XCTAssertNil(TreeFilter.apply(TreeFilter.Criteria(text: "nothinghere"), to: tree))
    }

    func testCriteriaActivation() {
        XCTAssertFalse(TreeFilter.Criteria().isActive)
        XCTAssertFalse(TreeFilter.Criteria(text: "   ").isActive)
        XCTAssertTrue(TreeFilter.Criteria(minimumSize: 1).isActive)
        XCTAssertTrue(TreeFilter.Criteria(text: "a").isActive)
    }
}

final class VolumeInventoryTests: XCTestCase {

    func testBootVolumeIsListedFirst() {
        let volumes = VolumeInventory.mounted()
        XCTAssertFalse(volumes.isEmpty)
        XCTAssertEqual(volumes.first?.url.path, "/")
        XCTAssertGreaterThan(volumes.first?.totalCapacity ?? 0, 0)
    }

    func testHiddenSystemVolumesAreNotOffered() {
        let paths = Set(VolumeInventory.mounted().map(\.url.path))
        for hidden in ["/System/Volumes/VM", "/System/Volumes/Preboot",
                       "/System/Volumes/Update", "/System/Volumes/xarts"] {
            XCTAssertFalse(paths.contains(hidden), "\(hidden) should not be offered")
        }
    }

    func testCapacityArithmeticIsConsistent() {
        for volume in VolumeInventory.mounted() where volume.totalCapacity > 0 {
            XCTAssertEqual(volume.usedCapacity,
                           volume.totalCapacity - volume.availableCapacity)
            XCTAssertGreaterThanOrEqual(volume.usedFraction, 0)
            XCTAssertLessThanOrEqual(volume.usedFraction, 1)
        }
    }

    func testVolumeRootIsRecognizedButSubfoldersAreNot() {
        let root = VolumeInventory.capacity(forScanRoot: "/")
        XCTAssertNotNil(root)
        XCTAssertTrue(root?.isVolumeRoot ?? false)

        let home = VolumeInventory.capacity(forScanRoot: NSHomeDirectory())
        XCTAssertNotNil(home, "a subfolder still resolves to its volume")
        XCTAssertFalse(home?.isVolumeRoot ?? true, "but it is not the volume root")
    }
}

final class FullDiskAccessTests: XCTestCase {

    /// The value depends on how the test host was granted, so only the contract
    /// is asserted: it answers without throwing or hanging.
    func testProbeAnswersQuickly() {
        let started = Date()
        _ = FullDiskAccess.isGranted
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
    }
}

@MainActor
final class CapacityContextTests: XCTestCase {

    private func makeResult(rootPath: String, size: UInt64) -> ScanResult {
        let child = FileNode(name: "stuff", size: size, kind: .directory, fileCount: 3,
                             children: [FileNode(name: "big.bin", size: size,
                                                 kind: .file, fileCount: 3)])
        let root = FileNode(name: rootPath, size: size, kind: .directory,
                            fileCount: 3, children: [child])
        return ScanResult(root: root, rootPath: rootPath, elapsed: 1, fileCount: 3,
                          directoryCount: 2, hardlinkDuplicatesSkipped: 0,
                          hardlinkBytesSkipped: 0, unreadableCount: 0,
                          unreadablePaths: [], skippedMountPoints: [])
    }

    func testVolumeRootScanAddsFreeSpaceAndUnattributedRegions() throws {
        let model = ViewerModel()
        model.adopt(makeResult(rootPath: "/", size: 1_000_000))
        try XCTSkipUnless(model.scanRootIsVolumeRoot && model.volume != nil)

        XCTAssertTrue(model.showsCapacityContext)
        let display = try XCTUnwrap(model.displayNode)

        let free = display.children.first { $0.flags.contains(.freeSpace) }
        XCTAssertNotNil(free, "free space should be represented")
        XCTAssertEqual(free?.size, model.volume?.availableCapacity)

        // The scan is tiny next to the volume, so almost all of it is unattributed.
        let unattributed = display.children.first { $0.flags.contains(.unaccounted) }
        XCTAssertNotNil(unattributed)
        XCTAssertEqual(unattributed?.size, model.unaccountedBytes)

        // Everything together should account for the volume.
        let total = display.children.reduce(UInt64(0)) { $0 + $1.size }
        XCTAssertEqual(total, model.volume?.totalCapacity)
    }

    func testSubfolderScanDoesNotClaimFreeSpace() {
        let model = ViewerModel()
        model.adopt(makeResult(rootPath: NSHomeDirectory(), size: 1_000_000))
        XCTAssertFalse(model.scanRootIsVolumeRoot)
        XCTAssertFalse(model.showsCapacityContext)
        XCTAssertEqual(model.displayNode?.children.count, 1)
    }

    func testDrillingDownDropsCapacityContext() throws {
        let model = ViewerModel()
        model.adopt(makeResult(rootPath: "/", size: 1_000_000))
        try XCTSkipUnless(model.showsCapacityContext)

        model.drill(toChildNamed: "/stuff")
        XCTAssertEqual(model.focusedPath, "/stuff")
        XCTAssertFalse(model.showsCapacityContext, "free space is a whole-volume statement")
        XCTAssertNil(model.displayNode?.children.first { $0.flags.contains(.freeSpace) })
    }

    func testFilteringDropsCapacityContext() throws {
        let model = ViewerModel()
        model.adopt(makeResult(rootPath: "/", size: 1_000_000))
        try XCTSkipUnless(model.showsCapacityContext)

        model.filter.text = "big"
        XCTAssertFalse(model.showsCapacityContext)
        XCTAssertNil(model.displayNode?.children.first { $0.flags.contains(.freeSpace) })
    }

    func testTurningFreeSpaceOffRemovesIt() throws {
        let model = ViewerModel()
        model.adopt(makeResult(rootPath: "/", size: 1_000_000))
        try XCTSkipUnless(model.showsCapacityContext)

        model.showsFreeSpace = false
        XCTAssertFalse(model.showsCapacityContext)
    }

    func testLargestItemsAreSortedAndCapped() {
        let model = ViewerModel()
        var children: [FileNode] = []
        for index in 1...40 {
            children.append(FileNode(name: "f\(index)", size: UInt64(index * 100),
                                     kind: .file, fileCount: 1))
        }
        children.sort { $0.size > $1.size }
        let root = FileNode(name: "root", size: children.reduce(0) { $0 + $1.size },
                            kind: .directory, fileCount: 40, children: children)
        model.adopt(ScanResult(root: root, rootPath: "/nowhere", elapsed: 0, fileCount: 40,
                               directoryCount: 1, hardlinkDuplicatesSkipped: 0,
                               hardlinkBytesSkipped: 0, unreadableCount: 0,
                               unreadablePaths: [], skippedMountPoints: []))

        let items = model.largestItems()
        XCTAssertEqual(items.count, 20)
        XCTAssertEqual(items.map(\.size), items.map(\.size).sorted(by: >))
        XCTAssertEqual(items.first?.name, "f40")
    }

    func testIdentityChangesWithEveryInputThatChangesGeometry() {
        let model = ViewerModel()
        model.adopt(makeResult(rootPath: "/nowhere", size: 1_000))
        var seen = Set<String>()

        seen.insert(model.identity)
        model.filter.text = "abc"
        seen.insert(model.identity)
        model.filter.minimumSize = 500
        seen.insert(model.identity)
        model.filter = TreeFilter.Criteria()
        model.drill(toChildNamed: "/nowhere/stuff")
        seen.insert(model.identity)

        XCTAssertEqual(seen.count, 4, "each input must produce a distinct cache key")
    }

    func testSelectionRoundTripsFromALaidOutRect() {
        let rect = LaidOutRect(frame: .zero, depth: 2, size: 4_096, kind: .file, flags: [],
                               modifiedEpoch: 0, name: "a.bin", path: "/x/a.bin",
                               aggregatedFileCount: 0)
        let selection = ViewerModel.Selection(rect)
        XCTAssertEqual(selection.path, "/x/a.bin")
        XCTAssertEqual(selection.name, "a.bin")
        XCTAssertEqual(selection.size, 4_096)
        XCTAssertFalse(selection.isAggregate)
    }

    func testAggregateSelectionUsesItsDisplayName() {
        let rect = LaidOutRect(frame: .zero, depth: 2, size: 10, kind: .file, flags: [],
                               modifiedEpoch: 0, name: "", path: "/x",
                               aggregatedFileCount: 1_234)
        let selection = ViewerModel.Selection(rect)
        XCTAssertEqual(selection.name, "…and 1,234 smaller files")
        XCTAssertTrue(selection.isAggregate)
    }
}
