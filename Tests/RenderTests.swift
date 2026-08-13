import XCTest
import CoreGraphics
import AppKit
@testable import DiskUsage

final class TreemapHitIndexTests: XCTestCase {

    private func sampleTree() -> FileNode {
        func file(_ name: String, _ size: UInt64) -> FileNode {
            FileNode(name: name, size: size, kind: .file, fileCount: 1)
        }
        func dir(_ name: String, _ children: [FileNode]) -> FileNode {
            let sorted = children.sorted { $0.size > $1.size }
            return FileNode(name: name, size: sorted.reduce(0) { $0 + $1.size },
                            kind: .directory,
                            fileCount: sorted.reduce(0) { $0 + $1.fileCount },
                            children: sorted)
        }
        var top: [FileNode] = []
        for group in 0..<12 {
            var inner: [FileNode] = []
            for item in 0..<25 {
                inner.append(file("f\(group)-\(item).bin", UInt64((item + 1) * 700 + group * 90)))
            }
            inner.append(dir("nested\(group)", (0..<10).map {
                file("n\($0).bin", UInt64(($0 + 1) * 300))
            }))
            top.append(dir("group\(group)", inner))
        }
        return dir("root", top)
    }

    /// The index must agree with an exhaustive scan everywhere, which is the
    /// only thing that makes replacing the scan safe.
    func testAgreesWithBruteForceEverywhere() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let rects = TreemapLayout.layout(sampleTree(), in: bounds, rootPath: "/root")
        let index = TreemapHitIndex(rects: rects, bounds: bounds)

        var checked = 0
        for x in stride(from: 0.5, to: 800, by: 6.5) {
            for y in stride(from: 0.5, to: 600, by: 6.5) {
                let point = CGPoint(x: x, y: y)

                var expected: Int?
                var expectedDepth: Int32 = -1
                for (candidateIndex, rect) in rects.enumerated()
                where rect.frame.contains(point) && rect.depth >= expectedDepth {
                    expectedDepth = rect.depth
                    expected = candidateIndex
                }

                let actual = index.hitIndex(at: point, in: rects)
                if let expected, let actual {
                    // Distinct rectangles may coincide; compare what the user sees.
                    XCTAssertEqual(rects[actual].frame, rects[expected].frame,
                                   "mismatch at \(point)")
                    XCTAssertEqual(rects[actual].depth, rects[expected].depth)
                } else {
                    XCTAssertEqual(actual == nil, expected == nil, "mismatch at \(point)")
                }
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 10_000)
    }

    func testReturnsDeepestRectangleNotTheRoot() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let rects = TreemapLayout.layout(sampleTree(), in: bounds, rootPath: "/root")
        let index = TreemapHitIndex(rects: rects, bounds: bounds)

        guard let deep = rects.filter({ $0.depth >= 2 && $0.frame.width > 4 && $0.frame.height > 4 })
            .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        else { return XCTFail("no deep rect") }

        let hit = index.hitIndex(at: CGPoint(x: deep.frame.midX, y: deep.frame.midY), in: rects)
        XCTAssertNotNil(hit)
        XCTAssertGreaterThanOrEqual(rects[hit!].depth, deep.depth)
    }

    func testPointsOutsideBoundsMiss() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 150)
        let rects = TreemapLayout.layout(sampleTree(), in: bounds, rootPath: "/root")
        let index = TreemapHitIndex(rects: rects, bounds: bounds)

        XCTAssertNil(index.hitIndex(at: CGPoint(x: -5, y: 20), in: rects))
        XCTAssertNil(index.hitIndex(at: CGPoint(x: 500, y: 20), in: rects))
        XCTAssertNil(index.hitIndex(at: CGPoint(x: 20, y: 900), in: rects))
    }

    func testEmptyInputIsSafe() {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let index = TreemapHitIndex(rects: [], bounds: bounds)
        XCTAssertNil(index.hitIndex(at: CGPoint(x: 50, y: 50), in: []))
    }

    /// The point of the structure: entries stay near `levels × cells` rather
    /// than blowing up with rectangle count.
    func testIndexSizeStaysProportionateToDepth() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let rects = TreemapLayout.layout(sampleTree(), in: bounds, rootPath: "/root")
        let index = TreemapHitIndex(rects: rects, bounds: bounds, cellSize: 24)

        let cells = Int((800.0 / 24).rounded(.up)) * Int((600.0 / 24).rounded(.up))
        let maxDepth = Int(rects.map(\.depth).max() ?? 0) + 1
        XCTAssertLessThan(index.entryCount, cells * maxDepth * 2)
    }
}

final class FileCategoryTests: XCTestCase {

    private let classifier = FileCategoryClassifier()

    func testRecognisesEachCategory() {
        XCTAssertEqual(classifier.category(forFileNamed: "holiday.jpg"), .image)
        XCTAssertEqual(classifier.category(forFileNamed: "clip.mp4"), .video)
        XCTAssertEqual(classifier.category(forFileNamed: "song.flac"), .audio)
        XCTAssertEqual(classifier.category(forFileNamed: "main.swift"), .code)
        XCTAssertEqual(classifier.category(forFileNamed: "backup.zip"), .archive)
        XCTAssertEqual(classifier.category(forFileNamed: "report.pdf"), .document)
    }

    /// Plenty of everyday languages have no registered system type, which is
    /// why the classifier carries its own list.
    func testCoversLanguagesTheSystemDoesNotKnow() {
        for name in ["lib.rs", "main.go", "app.tsx", "mod.zig", "build.gradle"] {
            XCTAssertEqual(classifier.category(forFileNamed: name), .code, "\(name)")
        }
    }

    func testDiskImagesCountAsArchives() {
        XCTAssertEqual(classifier.category(forFileNamed: "installer.dmg"), .archive)
        XCTAssertEqual(classifier.category(forFileNamed: "thing.pkg"), .archive)
    }

    func testUnknownAndExtensionlessFilesFallBackToOther() {
        XCTAssertEqual(classifier.category(forFileNamed: "Makefile"), .other)
        XCTAssertEqual(classifier.category(forFileNamed: "cache-9f2e1a"), .other)
        XCTAssertEqual(classifier.category(forFileNamed: ".hidden"), .other)
        XCTAssertEqual(classifier.category(forFileNamed: "weird.qqzzxx"), .other)
    }

    func testDirectoriesAndAggregatesAreNeutral() {
        let folder = LaidOutRect(frame: .zero, depth: 1, size: 10, kind: .directory, flags: [],
                                 modifiedEpoch: 0, name: "d", path: "/d", aggregatedFileCount: 0)
        XCTAssertEqual(classifier.category(for: folder), .folder)

        let aggregate = LaidOutRect(frame: .zero, depth: 1, size: 10, kind: .file, flags: [],
                                    modifiedEpoch: 0, name: "", path: "/d", aggregatedFileCount: 40)
        XCTAssertEqual(classifier.category(for: aggregate), .other)
    }

    func testRepeatedLookupsAreConsistent() {
        for _ in 0..<200 {
            XCTAssertEqual(classifier.category(forFileNamed: "a.png"), .image)
            XCTAssertEqual(classifier.category(forFileNamed: "b.rs"), .code)
        }
    }
}

final class TreemapPaletteTests: XCTestCase {

    private func rect(kind: FileNode.Kind, depth: Int32 = 3,
                      modified: Int32 = 0) -> LaidOutRect {
        LaidOutRect(frame: .zero, depth: depth, size: 1, kind: kind, flags: [],
                    modifiedEpoch: modified, name: "x", path: "/x", aggregatedFileCount: 0)
    }

    func testFileTypeModeUsesTheCategory() {
        let index = TreemapPalette.fillIndex(
            for: rect(kind: .file), category: .audio, mode: .fileType,
            referenceEpoch: 0, maximumDepth: 8)
        XCTAssertEqual(index, Int(FileCategory.audio.rawValue))
    }

    func testSequentialModesLeaveDirectoriesNeutral() {
        for mode in [ColorMode.depth, .modificationAge] {
            let index = TreemapPalette.fillIndex(
                for: rect(kind: .directory), category: .folder, mode: mode,
                referenceEpoch: 0, maximumDepth: 8)
            XCTAssertEqual(index, -1, "\(mode) should not colour directories")
        }
    }

    func testDepthUsesTheWholeRampRegardlessOfTreeDepth() {
        for maximumDepth in [Int32(4), 9, 22] {
            let shallow = TreemapPalette.fillIndex(
                for: rect(kind: .file, depth: 1), category: .other, mode: .depth,
                referenceEpoch: 0, maximumDepth: maximumDepth)
            let deepest = TreemapPalette.fillIndex(
                for: rect(kind: .file, depth: maximumDepth), category: .other, mode: .depth,
                referenceEpoch: 0, maximumDepth: maximumDepth)
            XCTAssertEqual(shallow, 0, "max \(maximumDepth)")
            XCTAssertEqual(deepest, TreemapPalette.sequentialStepCount - 1, "max \(maximumDepth)")
        }
    }

    func testOlderFilesLandFurtherAlongTheRamp() {
        let now = Int32(800_000_000)
        let day: Int32 = 86_400
        var previous = -1
        for ageInDays in [0, 3, 10, 40, 120, 400, 1200, 4000] {
            let index = TreemapPalette.fillIndex(
                for: rect(kind: .file, modified: now - Int32(ageInDays) * day),
                category: .other, mode: .modificationAge,
                referenceEpoch: now, maximumDepth: 8)
            XCTAssertGreaterThanOrEqual(index, previous, "age \(ageInDays)d went backwards")
            previous = index
        }
        XCTAssertGreaterThan(previous, 0, "the ramp should actually be used")
    }

    func testBothAppearancesResolveCompletePalettes() {
        for dark in [false, true] {
            let palette = TreemapPalette.resolved(dark: dark)
            XCTAssertEqual(palette.categoryFills.count, FileCategory.allCases.count)
            XCTAssertEqual(palette.sequentialFills.count, TreemapPalette.sequentialStepCount)
            XCTAssertEqual(palette.isDark, dark)
        }
    }

    /// Light and dark are separately chosen steps, not the same values reused.
    func testDarkIsNotACopyOfLight() {
        let light = TreemapPalette.resolved(dark: false)
        let dark = TreemapPalette.resolved(dark: true)
        XCTAssertNotEqual(light.categoryFills[Int(FileCategory.image.rawValue)],
                          dark.categoryFills[Int(FileCategory.image.rawValue)])
        XCTAssertNotEqual(light.canvasBackground, dark.canvasBackground)
    }
}

@MainActor
final class TreemapViewTests: XCTestCase {

    private func tree() -> FileNode {
        let children = (1...60).map {
            FileNode(name: "f\($0).png", size: UInt64($0 * 1_500), kind: .file, fileCount: 1)
        }.sorted { $0.size > $1.size }
        return FileNode(name: "root", size: children.reduce(0) { $0 + $1.size },
                        kind: .directory, fileCount: Int32(children.count), children: children)
    }

    func testRendersInBothAppearancesAndEveryMode() {
        for mode in ColorMode.allCases {
            for dark in [false, true] {
                let view = TreemapView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
                view.node = tree()
                view.rootPath = "/root"
                view.identity = "test-\(mode.rawValue)-\(dark)"
                view.colorMode = mode

                let image = view.snapshotImage(dark: dark, scale: 1)
                XCTAssertNotNil(image, "\(mode) dark=\(dark)")
                XCTAssertEqual(image?.width, 400)
                XCTAssertEqual(image?.height, 300)
            }
        }
    }

    /// An empty folder still has one rectangle — itself — and drawing it as a
    /// single block is more informative than a blank view.
    /// Regression: the view's `draw(_:)` painted the cached map upside down.
    ///
    /// `renderBaseImage` mirrors its bitmap context so layout coordinates land
    /// correctly, and `isFlipped` mirrors the view's CTM as well, so blitting
    /// the image without compensating flipped it twice. Nothing else moved —
    /// hit-testing, the hover highlight and the selection ring all work in
    /// layout coordinates — so hovering the lower half highlighted a rectangle
    /// that appeared in the upper half.
    ///
    /// It survived visual checking because those checks rendered offscreen and
    /// never went through `draw(_:)`, and because a treemap looks equally
    /// plausible either way up. This test goes through the real draw path and
    /// pins the orientation against a deliberately lopsided tree.
    func testViewDrawsTheSameWayUpAsTheLayout() throws {
        // One dominant image file, then small archives: squarified in a portrait
        // rectangle this puts a teal band across the top and red along the bottom.
        var children = [FileNode(name: "huge.png", size: 2_000_000, kind: .file, fileCount: 1)]
        for index in 0..<12 {
            children.append(FileNode(name: "small\(index).zip", size: 40_000,
                                     kind: .file, fileCount: 1))
        }
        children.sort { $0.size > $1.size }
        let tree = FileNode(name: "root", size: children.reduce(0) { $0 + $1.size },
                            kind: .directory, fileCount: Int32(children.count),
                            children: children)

        let view = TreemapView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        view.appearance = NSAppearance(named: .aqua)
        view.node = tree
        view.rootPath = "/root"
        view.identity = "orientation"

        let onscreen = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: onscreen)
        assertImageOrientation(onscreen, label: "view draw path")

        let offscreen = NSBitmapImageRep(
            cgImage: try XCTUnwrap(view.snapshotImage(dark: false, scale: 1)))
        assertImageOrientation(offscreen, label: "offscreen snapshot")
    }

    /// `NSBitmapImageRep.colorAt` uses a top-left origin, so this reads the way
    /// the picture does.
    private func assertImageOrientation(
        _ rep: NSBitmapImageRep, label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let x = rep.pixelsWide / 2
        guard let top = rep.colorAt(x: x, y: rep.pixelsHigh / 10)?.usingColorSpace(.sRGB),
              let bottom = rep.colorAt(x: x, y: rep.pixelsHigh * 9 / 10)?.usingColorSpace(.sRGB)
        else { return XCTFail("could not sample \(label)", file: file, line: line) }

        XCTAssertGreaterThan(
            top.greenComponent, top.redComponent + 0.2,
            "\(label): the top should be the dominant image file (teal), not the archives",
            file: file, line: line)
        XCTAssertGreaterThan(
            bottom.redComponent, bottom.greenComponent + 0.2,
            "\(label): the bottom should be the archives (red), not the image",
            file: file, line: line)
    }

    func testEmptyFolderRendersAsASingleBlock() {
        let view = TreemapView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        view.node = FileNode(name: "empty", size: 0, kind: .directory)
        view.identity = "empty"
        let image = view.snapshotImage(dark: false, scale: 1)
        XCTAssertNotNil(image)
        XCTAssertEqual(image?.width, 200)
    }

    func testZeroSizedViewProducesNoImage() {
        let view = TreemapView(frame: .zero)
        view.node = FileNode(name: "empty", size: 0, kind: .directory)
        view.identity = "zero"
        XCTAssertNil(view.snapshotImage(dark: false, scale: 1))
    }
}

@MainActor
final class ViewerModelTests: XCTestCase {

    private func result() -> ScanResult {
        let leaf = FileNode(name: "leaf.bin", size: 100, kind: .file, fileCount: 1)
        let inner = FileNode(name: "inner", size: 100, kind: .directory, fileCount: 1,
                             children: [leaf])
        let root = FileNode(name: "root", size: 100, kind: .directory, fileCount: 1,
                            children: [inner])
        return ScanResult(root: root, rootPath: "/root", elapsed: 1, fileCount: 1,
                          directoryCount: 2, hardlinkDuplicatesSkipped: 0,
                          hardlinkBytesSkipped: 0, unreadableCount: 0,
                          unreadablePaths: [], skippedMountPoints: [])
    }

    func testDrillDownAndBackUp() {
        let model = ViewerModel()
        model.adopt(result())
        XCTAssertEqual(model.focusedPath, "/root")

        let rect = LaidOutRect(frame: .zero, depth: 1, size: 100, kind: .directory, flags: [],
                               modifiedEpoch: 0, name: "inner", path: "/root/inner",
                               aggregatedFileCount: 0)
        model.drill(into: rect)
        XCTAssertEqual(model.focusedPath, "/root/inner")
        XCTAssertEqual(model.focusedNode?.name, "inner")

        model.goUp()
        XCTAssertEqual(model.focusedPath, "/root")
    }

    func testDrillingIntoAFileOrAggregateIsIgnored() {
        let model = ViewerModel()
        model.adopt(result())

        let file = LaidOutRect(frame: .zero, depth: 1, size: 1, kind: .file, flags: [],
                               modifiedEpoch: 0, name: "leaf.bin", path: "/root/leaf.bin",
                               aggregatedFileCount: 0)
        model.drill(into: file)
        XCTAssertEqual(model.focusedPath, "/root")

        let aggregate = LaidOutRect(frame: .zero, depth: 1, size: 1, kind: .directory, flags: [],
                                    modifiedEpoch: 0, name: "", path: "/root",
                                    aggregatedFileCount: 12)
        model.drill(into: aggregate)
        XCTAssertEqual(model.focusedPath, "/root")
    }

    func testBreadcrumbsTrackFocusAndNavigateBack() {
        let model = ViewerModel()
        model.adopt(result())
        model.drill(into: LaidOutRect(frame: .zero, depth: 1, size: 100, kind: .directory,
                                      flags: [], modifiedEpoch: 0, name: "inner",
                                      path: "/root/inner", aggregatedFileCount: 0))

        XCTAssertEqual(model.breadcrumbs.map(\.name), ["root", "inner"])
        model.navigate(toCrumb: 0)
        XCTAssertEqual(model.focusedPath, "/root")
    }

    /// The layout cache is keyed on this, so it must change with the focus and
    /// with the scan.
    func testIdentityDistinguishesScansAndFocus() {
        let model = ViewerModel()
        model.adopt(result())
        let atRoot = model.identity

        model.drill(into: LaidOutRect(frame: .zero, depth: 1, size: 100, kind: .directory,
                                      flags: [], modifiedEpoch: 0, name: "inner",
                                      path: "/root/inner", aggregatedFileCount: 0))
        XCTAssertNotEqual(model.identity, atRoot)

        model.adopt(result())
        XCTAssertNotEqual(model.identity, atRoot, "a new scan is a new tree")
    }
}
