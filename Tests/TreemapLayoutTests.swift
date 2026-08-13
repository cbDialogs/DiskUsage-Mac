import XCTest
import CoreGraphics
@testable import DiskUsage

final class SquarifyTests: XCTestCase {

    /// The worked example from Bruls, Huizing & van Wijk: areas 6,6,4,3,2,2,1
    /// in a 6×4 rectangle. The paper's first row is the two 6s as a pair of
    /// 3×2 rectangles filling the left third.
    func testMatchesThePaperWorkedExample() {
        let rect = CGRect(x: 0, y: 0, width: 6, height: 4)
        let frames = TreemapLayout.squarify(areas: [6, 6, 4, 3, 2, 2, 1], in: rect)

        XCTAssertEqual(frames.count, 7)
        XCTAssertEqual(frames[0], CGRect(x: 0, y: 0, width: 3, height: 2))
        XCTAssertEqual(frames[1], CGRect(x: 0, y: 2, width: 3, height: 2))

        // Second row is 4 and 3, in the 3-wide column that is left over.
        XCTAssertEqual(frames[2].minX, 3, accuracy: 1e-9)
        XCTAssertEqual(frames[3].minX, frames[2].maxX, accuracy: 1e-9)
        XCTAssertEqual(frames[2].height, frames[3].height, accuracy: 1e-9)
    }

    func testAreasArePreservedExactly() {
        let areas: [Double] = [50, 30, 12, 5, 2, 1]
        let rect = CGRect(x: 10, y: 20, width: 100, height: 100)
        let scale = Double(rect.width * rect.height) / areas.reduce(0, +)
        let scaled = areas.map { $0 * scale }

        for (index, frame) in TreemapLayout.squarify(areas: scaled, in: rect).enumerated() {
            XCTAssertEqual(Double(frame.width * frame.height), scaled[index],
                           accuracy: scaled[index] * 1e-6,
                           "area \(index) drifted")
        }
    }

    func testTilesTheRectangleWithoutGapsOrOverlap() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 300)
        let areas = stride(from: 120.0, through: 1.0, by: -1.0).map { $0 }
        let scale = Double(rect.width * rect.height) / areas.reduce(0, +)
        let frames = TreemapLayout.squarify(areas: areas.map { $0 * scale }, in: rect)

        let covered = frames.reduce(0.0) { $0 + Double($1.width * $1.height) }
        XCTAssertEqual(covered, Double(rect.width * rect.height),
                       accuracy: 1e-6, "coverage must be exact")

        for (a, b) in pairs(of: frames) {
            XCTAssertFalse(a.intersects(b), "\(a) overlaps \(b)")
        }
    }

    /// The whole reason for choosing squarified over slice-and-dice.
    func testKeepsAspectRatiosNearSquare() {
        let rect = CGRect(x: 0, y: 0, width: 800, height: 600)
        let areas = (1...200).map { Double(201 - $0) }
        let scale = Double(rect.width * rect.height) / areas.reduce(0, +)
        let frames = TreemapLayout.squarify(areas: areas.map { $0 * scale }, in: rect)

        let ratios = frames.filter { $0.width > 0 && $0.height > 0 }
            .map { Double(max($0.width, $0.height) / min($0.width, $0.height)) }
        let median = ratios.sorted()[ratios.count / 2]

        XCTAssertLessThan(median, 2.5, "median aspect ratio should stay near square")
        XCTAssertLessThan(ratios.max() ?? 0, 25, "no extreme slivers")
    }

    func testSingleAreaFillsTheRectangle() {
        let rect = CGRect(x: 5, y: 7, width: 40, height: 20)
        let frames = TreemapLayout.squarify(areas: [800], in: rect)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0], rect)
    }

    func testZeroAreasProduceEmptyRectangles() {
        let rect = CGRect(x: 0, y: 0, width: 10, height: 10)
        let frames = TreemapLayout.squarify(areas: [100, 0, 0], in: rect)
        XCTAssertEqual(frames[0].width * frames[0].height, 100, accuracy: 1e-9)
        XCTAssertTrue(frames[1].isEmpty)
        XCTAssertTrue(frames[2].isEmpty)
    }

    func testEmptyInputAndDegenerateRectangles() {
        XCTAssertTrue(TreemapLayout.squarify(areas: [], in: CGRect(x: 0, y: 0, width: 5, height: 5)).isEmpty)
        XCTAssertEqual(
            TreemapLayout.squarify(areas: [1, 2], in: CGRect(x: 0, y: 0, width: 0, height: 5)),
            [.zero, .zero])
    }

    private func pairs(of frames: [CGRect]) -> [(CGRect, CGRect)] {
        var result: [(CGRect, CGRect)] = []
        for i in 0..<frames.count {
            for j in (i + 1)..<frames.count {
                let a = frames[i].insetBy(dx: 0.001, dy: 0.001)
                let b = frames[j].insetBy(dx: 0.001, dy: 0.001)
                if !a.isNull && !b.isNull && a.width > 0 && b.width > 0 { result.append((a, b)) }
            }
        }
        return result
    }
}

final class TreemapLayoutTests: XCTestCase {

    // MARK: Tree builders

    private func file(_ name: String, _ size: UInt64) -> FileNode {
        FileNode(name: name, size: size, kind: .file, fileCount: 1)
    }

    private func directory(_ name: String, _ children: [FileNode],
                           kind: FileNode.Kind = .directory) -> FileNode {
        let sorted = children.sorted { $0.size > $1.size }
        return FileNode(
            name: name,
            size: sorted.reduce(0) { $0 + $1.size },
            kind: kind,
            fileCount: sorted.reduce(0) { $0 + $1.fileCount },
            children: sorted)
    }

    private var sampleTree: FileNode {
        directory("root", [
            directory("photos", [file("a.jpg", 4_000), file("b.jpg", 3_000), file("c.jpg", 1_000)]),
            directory("code", [
                directory("src", [file("main.swift", 900), file("util.swift", 600)]),
                file("README.md", 200),
            ]),
            file("movie.mp4", 6_000),
        ])
    }

    private var canvas: CGRect { CGRect(x: 0, y: 0, width: 600, height: 400) }

    private func noInset() -> LayoutOptions {
        var options = LayoutOptions()
        options.nestingInset = 0
        return options
    }

    // MARK: Invariants

    /// Requested invariant #1.
    func testChildAreasSumToTheirParentArea() {
        let rects = TreemapLayout.layout(sampleTree, in: canvas, rootPath: "/root", options: noInset())
        let byPath = Dictionary(grouping: rects, by: \.path)

        for parent in rects where !parent.isAggregate {
            let children = rects.filter { $0.depth == parent.depth + 1 && isInside($0, parent) }
            guard !children.isEmpty else { continue }
            let childArea = children.reduce(0.0) { $0 + Double($1.frame.width * $1.frame.height) }
            let parentArea = Double(parent.frame.width * parent.frame.height)
            XCTAssertEqual(childArea, parentArea, accuracy: parentArea * 1e-6,
                           "children of \(parent.path) do not fill it")
        }
        XCTAssertFalse(byPath.isEmpty)
    }

    /// Requested invariant #2.
    func testNoRectangleEscapesItsParent() {
        let rects = TreemapLayout.layout(sampleTree, in: canvas, rootPath: "/root")
        let root = rects[0].frame

        for rect in rects {
            XCTAssertTrue(root.insetBy(dx: -0.001, dy: -0.001).contains(rect.frame),
                          "\(rect.path) escapes the root")
        }

        // And each child is strictly inside its own parent, which the nesting
        // inset is what guarantees.
        for parent in rects where parent.depth > 0 {
            guard let owner = rects.first(where: {
                $0.depth == parent.depth - 1 && isInside(parent, $0)
            }) else { continue }
            XCTAssertTrue(owner.frame.insetBy(dx: -0.001, dy: -0.001).contains(parent.frame))
        }
    }

    func testRootFillsTheCanvasAndComesFirst() {
        let rects = TreemapLayout.layout(sampleTree, in: canvas, rootPath: "/root")
        XCTAssertEqual(rects.first?.frame, canvas)
        XCTAssertEqual(rects.first?.depth, 0)
        XCTAssertEqual(rects.first?.path, "/root")
    }

    func testParentsPrecedeChildrenSoPaintingOrderIsCorrect() {
        let rects = TreemapLayout.layout(sampleTree, in: canvas, rootPath: "/root")
        var seenDepths: [Int32: Int] = [:]
        for (index, rect) in rects.enumerated() {
            if let parentIndex = seenDepths[rect.depth - 1] {
                XCTAssertLessThan(parentIndex, index)
            }
            seenDepths[rect.depth] = index
        }
    }

    func testPathsAreBuiltDuringDescent() {
        let rects = TreemapLayout.layout(sampleTree, in: canvas, rootPath: "/root")
        let paths = Set(rects.map(\.path))
        XCTAssertTrue(paths.contains("/root/photos/a.jpg"))
        XCTAssertTrue(paths.contains("/root/code/src/main.swift"))
    }

    func testLayoutIsPureAndDeterministic() {
        let first = TreemapLayout.layout(sampleTree, in: canvas, rootPath: "/root")
        let second = TreemapLayout.layout(sampleTree, in: canvas, rootPath: "/root")
        XCTAssertEqual(first, second)
    }

    func testAreaIsProportionalToSize() {
        let rects = TreemapLayout.layout(sampleTree, in: canvas, rootPath: "/root", options: noInset())
        let movie = try? XCTUnwrap(rects.first { $0.name == "movie.mp4" })
        let photos = try? XCTUnwrap(rects.first { $0.name == "photos" })
        guard let movie, let photos else { return XCTFail("missing nodes") }

        // 6000 bytes against 8000 bytes.
        let ratio = Double(movie.frame.width * movie.frame.height)
            / Double(photos.frame.width * photos.frame.height)
        XCTAssertEqual(ratio, 6.0 / 8.0, accuracy: 0.01)
    }

    // MARK: Culling

    func testTinyChildrenCollapseIntoOneAggregateRectangle() {
        var children = [file("big.bin", 10_000_000)]
        for index in 0..<5_000 { children.append(file("tiny\(index).bin", 10)) }
        let tree = directory("root", children)

        let rects = TreemapLayout.layout(tree, in: canvas, rootPath: "/root")
        let aggregates = rects.filter(\.isAggregate)

        XCTAssertEqual(aggregates.count, 1)
        XCTAssertEqual(aggregates[0].aggregatedFileCount, 5_000)
        XCTAssertEqual(aggregates[0].displayName, "…and 5,000 smaller files")
        XCTAssertLessThan(rects.count, 100, "5,000 slivers must not reach the renderer")
    }

    func testAggregateCarriesTheCombinedSize() {
        var children = [file("big.bin", 10_000_000)]
        for index in 0..<1_000 { children.append(file("tiny\(index).bin", 100)) }

        let rects = TreemapLayout.layout(directory("root", children), in: canvas, rootPath: "/root")
        let aggregate = rects.first(where: \.isAggregate)
        XCTAssertEqual(aggregate?.size, 100_000)
    }

    func testASingleSmallChildIsDrawnAsItselfNotAsAnAggregate() {
        let tree = directory("root", [file("big.bin", 10_000_000), file("small.bin", 1)])
        let rects = TreemapLayout.layout(tree, in: canvas, rootPath: "/root")

        XCTAssertTrue(rects.filter(\.isAggregate).isEmpty)
        XCTAssertNotNil(rects.first { $0.name == "small.bin" })
    }

    func testRecursionStopsBelowTheMinimumSide() {
        // A directory whose own rectangle is a sliver must not be subdivided.
        var children = [file("huge.bin", 100_000_000)]
        children.append(directory("cramped", (0..<50).map { file("f\($0)", 20) }))
        let rects = TreemapLayout.layout(directory("root", children), in: canvas, rootPath: "/root")

        let cramped = rects.first { $0.name == "cramped" }
        XCTAssertNotNil(cramped)
        let descendants = rects.filter { $0.path.hasPrefix("/root/cramped/") }
        XCTAssertTrue(descendants.isEmpty, "should not descend into a sliver")
    }

    /// A parent can clear the recursion test on its frame and still have no
    /// usable interior once the nesting inset is taken off.
    func testElongatedParentIsNotSubdividedIntoHairlines() {
        var options = LayoutOptions()
        options.nestingInset = 1
        options.minimumRecursionSide = 2

        // 300 × 2.5 outer leaves 298 × 0.5 of interior.
        let thin = directory("thin", (0..<40).map { file("f\($0)", 100) })
        let rects = TreemapLayout.layout(
            thin, in: CGRect(x: 0, y: 0, width: 300, height: 2.5), options: options)

        XCTAssertEqual(rects.count, 1, "a sliver parent should be one solid block")
    }

    /// Rectangles that clear the *area* threshold but come out as hairlines
    /// because the parent is elongated get folded into the aggregate.
    func testHairlineSiblingsMergeIntoTheAggregate() {
        var options = LayoutOptions()
        options.nestingInset = 0
        options.minimumVisibleSide = 1

        // One dominant child plus a long tail, in a wide flat rectangle.
        var children = [file("dominant.bin", 2_000_000)]
        for index in 0..<400 { children.append(file("t\(index).bin", 300)) }
        let tree = directory("root", children)

        let wide = CGRect(x: 0, y: 0, width: 1_200, height: 24)
        let rects = TreemapLayout.layout(tree, in: wide, rootPath: "/root", options: options)

        let hairlines = rects.filter {
            $0.depth > 0 && ($0.frame.width < 1 || $0.frame.height < 1)
        }
        XCTAssertLessThanOrEqual(hairlines.count, 1,
            "at most the aggregate itself may end up sub-point")

        // Area conservation must survive the second squarify pass.
        let children1 = rects.filter { $0.depth == 1 }
        let covered = children1.reduce(0.0) { $0 + Double($1.frame.width * $1.frame.height) }
        XCTAssertEqual(covered, Double(wide.width * wide.height), accuracy: 1e-6)
    }

    func testAggregateCountsFilesInsideCulledDirectories() {
        var children = [file("big.bin", 50_000_000)]
        children.append(directory("hidden", (0..<7).map { file("f\($0)", 5) }))
        children.append(directory("hidden2", (0..<3).map { file("g\($0)", 5) }))

        let rects = TreemapLayout.layout(directory("root", children), in: canvas, rootPath: "/root")
        if let aggregate = rects.first(where: \.isAggregate) {
            XCTAssertEqual(aggregate.aggregatedFileCount, 10, "7 + 3 files hidden")
        }
    }

    func testAggregatePluralisation() {
        let one = LaidOutRect(frame: .zero, depth: 1, size: 0, kind: .file, flags: [],
                              modifiedEpoch: 0, name: "", path: "", aggregatedFileCount: 1)
        XCTAssertEqual(one.displayName, "…and 1 smaller file")
    }

    // MARK: Bundles

    func testBundlesAreLeavesByDefaultAndOpenWhenAsked() {
        let bundle = directory("Sample.app", [file("binary", 5_000), file("resources", 3_000)],
                               kind: .bundle)
        let tree = directory("root", [bundle, file("other.bin", 4_000)])

        let collapsed = TreemapLayout.layout(tree, in: canvas, rootPath: "/root")
        XCTAssertTrue(collapsed.filter { $0.path.hasPrefix("/root/Sample.app/") }.isEmpty)

        var options = LayoutOptions()
        options.descendIntoBundles = true
        let expanded = TreemapLayout.layout(tree, in: canvas, rootPath: "/root", options: options)
        XCTAssertFalse(expanded.filter { $0.path.hasPrefix("/root/Sample.app/") }.isEmpty)
    }

    // MARK: Edge cases

    func testEmptyAndZeroSizedTrees() {
        let empty = FileNode(name: "empty", size: 0, kind: .directory)
        XCTAssertEqual(TreemapLayout.layout(empty, in: canvas).count, 1)

        let zeroChildren = FileNode(name: "root", size: 0, kind: .directory,
                                    children: [file("a", 0), file("b", 0)])
        XCTAssertEqual(TreemapLayout.layout(zeroChildren, in: canvas).count, 1,
                       "nothing to divide when everything is zero bytes")
    }

    func testDegenerateCanvasProducesNoRectangles() {
        XCTAssertTrue(TreemapLayout.layout(sampleTree, in: .zero).isEmpty)
        XCTAssertTrue(TreemapLayout.layout(
            sampleTree, in: CGRect(x: 0, y: 0, width: 100, height: 0)).isEmpty)
    }

    func testUnsortedChildrenAreHandled() {
        let unsorted = FileNode(
            name: "root", size: 600, kind: .directory, fileCount: 3,
            children: [file("small", 100), file("big", 300), file("mid", 200)])

        let rects = TreemapLayout.layout(unsorted, in: canvas, rootPath: "/root", options: noInset())
        let big = rects.first { $0.name == "big" }!
        let small = rects.first { $0.name == "small" }!
        XCTAssertGreaterThan(big.frame.width * big.frame.height,
                             small.frame.width * small.frame.height)
    }

    func testDepthIsRecorded() {
        let rects = TreemapLayout.layout(sampleTree, in: canvas, rootPath: "/root")
        XCTAssertEqual(rects.first { $0.name == "main.swift" }?.depth, 3)
    }

    func testMaximumDepthIsHonoured() {
        var node = file("leaf", 1_000)
        for level in 0..<30 { node = directory("level\(level)", [node]) }

        var options = LayoutOptions()
        options.maximumDepth = 5
        options.nestingInset = 0
        let rects = TreemapLayout.layout(node, in: canvas, options: options)
        XCTAssertLessThanOrEqual(rects.map(\.depth).max() ?? 0, 6)
    }

    private func isInside(_ inner: LaidOutRect, _ outer: LaidOutRect) -> Bool {
        outer.frame.insetBy(dx: -0.01, dy: -0.01).contains(inner.frame.insetBy(dx: 0.01, dy: 0.01))
            && inner.path.hasPrefix(outer.path)
    }
}

final class TreemapLayoutCacheTests: XCTestCase {

    private var tree: FileNode {
        FileNode(name: "root", size: 300, kind: .directory, fileCount: 2, children: [
            FileNode(name: "a", size: 200, kind: .file, fileCount: 1),
            FileNode(name: "b", size: 100, kind: .file, fileCount: 1),
        ])
    }

    func testRepeatedRequestsHitTheCache() {
        let cache = TreemapLayoutCache()
        let size = CGSize(width: 400, height: 300)

        let first = cache.rects(for: tree, identity: "scan-1", size: size, rootPath: "/root")
        let second = cache.rects(for: tree, identity: "scan-1", size: size, rootPath: "/root")

        XCTAssertEqual(first, second)
        XCTAssertEqual(cache.missCount, 1)
        XCTAssertEqual(cache.hitCount, 1)
    }

    func testSubPointResizesStillHit() {
        let cache = TreemapLayoutCache()
        _ = cache.rects(for: tree, identity: "s", size: CGSize(width: 400, height: 300), rootPath: "/")
        _ = cache.rects(for: tree, identity: "s", size: CGSize(width: 400.4, height: 299.8), rootPath: "/")
        XCTAssertEqual(cache.hitCount, 1, "rounding to whole points keeps live resize cheap")
    }

    func testResizeAndDrillDownMiss() {
        let cache = TreemapLayoutCache()
        _ = cache.rects(for: tree, identity: "s", size: CGSize(width: 400, height: 300), rootPath: "/")
        _ = cache.rects(for: tree, identity: "s", size: CGSize(width: 500, height: 300), rootPath: "/")
        _ = cache.rects(for: tree, identity: "s/a", size: CGSize(width: 400, height: 300), rootPath: "/")
        XCTAssertEqual(cache.missCount, 3)
    }

    func testPoppingBackUpIsStillCached() {
        let cache = TreemapLayoutCache()
        let size = CGSize(width: 400, height: 300)
        _ = cache.rects(for: tree, identity: "root", size: size, rootPath: "/")
        _ = cache.rects(for: tree, identity: "root/a", size: size, rootPath: "/")
        _ = cache.rects(for: tree, identity: "root", size: size, rootPath: "/")
        XCTAssertEqual(cache.hitCount, 1)
    }

    func testEvictionKeepsTheCacheBounded() {
        let cache = TreemapLayoutCache(capacity: 2)
        let size = CGSize(width: 400, height: 300)
        for index in 0..<4 {
            _ = cache.rects(for: tree, identity: "id\(index)", size: size, rootPath: "/")
        }
        _ = cache.rects(for: tree, identity: "id0", size: size, rootPath: "/")
        XCTAssertEqual(cache.hitCount, 0, "id0 should have been evicted")
    }

    func testOptionChangesInvalidate() {
        let cache = TreemapLayoutCache()
        let size = CGSize(width: 400, height: 300)
        var options = LayoutOptions()
        _ = cache.rects(for: tree, identity: "s", size: size, rootPath: "/", options: options)
        options.descendIntoBundles = true
        _ = cache.rects(for: tree, identity: "s", size: size, rootPath: "/", options: options)
        XCTAssertEqual(cache.missCount, 2)
    }
}
