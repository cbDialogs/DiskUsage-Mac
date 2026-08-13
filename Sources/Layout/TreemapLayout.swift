import CoreGraphics
import Foundation

/// Squarified treemap layout (Bruls, Huizing & van Wijk, 2000).
///
/// Pure: same inputs always produce the same output, no view state is read or
/// written, nothing is drawn. That is what makes it testable, cacheable, and
/// safe to run off the main thread.
///
/// ## Why squarified
///
/// Slice-and-dice alternates split direction per level, which on a directory of
/// a thousand files degenerates into hairline slivers — you cannot compare two
/// slivers by eye, so the areas stop meaning anything. Squarified instead packs
/// items into rows chosen to keep each rectangle's aspect ratio as close to 1 as
/// it can, which is what makes "this block is twice that block" legible.
///
/// The tradeoff is that squarified does not preserve order (a row is filled
/// greedily) and is not stable under small size changes — a rectangle can jump
/// to a different row when the view resizes by a point. For a disk map that is
/// the right trade; for something animating continuously it would not be.
enum TreemapLayout {

    /// Lays `node` out to fill `rect`.
    ///
    /// Output is in draw order: a parent always precedes its children, so a
    /// renderer painting the array front to back gets correct overlap for free.
    static func layout(
        _ node: FileNode,
        in rect: CGRect,
        rootPath: String = "",
        options: LayoutOptions = LayoutOptions()
    ) -> [LaidOutRect] {
        guard rect.width > 0, rect.height > 0 else { return [] }
        var output: [LaidOutRect] = []
        output.reserveCapacity(1024)
        place(node, in: rect, depth: 0, path: rootPath.isEmpty ? node.name : rootPath,
              options: options, into: &output)
        return output
    }

    // MARK: Recursive placement

    private static func place(
        _ node: FileNode,
        in frame: CGRect,
        depth: Int32,
        path: String,
        options: LayoutOptions,
        into output: inout [LaidOutRect]
    ) {
        output.append(LaidOutRect(
            frame: frame,
            depth: depth,
            size: node.size,
            kind: node.kind,
            flags: node.flags,
            modifiedEpoch: node.modifiedEpoch,
            name: node.name,
            path: path,
            aggregatedFileCount: 0))

        guard node.isDirectoryLike, !node.children.isEmpty else { return }
        guard options.descendIntoBundles || node.kind != .bundle else { return }
        guard depth < options.maximumDepth else { return }

        // Culling lever: below this the subdivision is invisible anyway, and
        // recursing costs real time on a tree with a million nodes.
        //
        // The test is on the *inset* rectangle, not the outer frame. That
        // distinction matters more than it looks: a 300×2.5 parent passes a
        // 2-point test on its frame, but the 1-point nesting inset leaves
        // 298×0.5 of usable space, and every child laid out in it is a hairline
        // no matter how good the squarification is.
        let inner = frame.insetBy(dx: options.nestingInset, dy: options.nestingInset)
        guard inner.width >= options.minimumRecursionSide,
              inner.height >= options.minimumRecursionSide else { return }

        // Squarify assumes descending input. Milestone 1's assembler already
        // sorts, so the common path is a single O(n) verification.
        var children = node.children
        if !isDescending(children) { children.sort { $0.size > $1.size } }

        let childTotal = children.reduce(UInt64(0)) { $0 &+ $1.size }
        guard childTotal > 0 else { return }

        // Scaled against the children's own total, not `node.size`. A directory
        // can be larger than the sum of its children — it has metadata of its
        // own, and the `/` residue pass prunes shells — and leaving that
        // difference as a gap would read as a rendering bug. The error is a few
        // hundred bytes per directory.
        let scale = Double(inner.width) * Double(inner.height) / Double(childTotal)

        // Two-stage culling. Stage one is by area, which is cheap and catches
        // the overwhelming majority: children are descending, so a binary
        // search finds where they stop being worth drawing individually.
        var items = layoutItems(
            children, scale: scale, minimumArea: options.minimumRectArea)
        var frames = squarify(areas: items.map { Double($0.size) * scale }, in: inner)

        // Stage two is by dimension, and needs the frames to exist first. An
        // elongated parent forces elongated children no matter how good the
        // squarification is, so some rectangles clear the area threshold and
        // still come out as hairlines. Merge the trailing run of those into the
        // aggregate and lay out once more. One retry only — the merged
        // rectangle is strictly larger than any it replaced, so a second pass
        // converges in practice and an unbounded loop would not pay for itself.
        if items.count > 1 {
            var keep = frames.count
            while keep > 0,
                  frames[keep - 1].width < options.minimumVisibleSide
                    || frames[keep - 1].height < options.minimumVisibleSide {
                keep -= 1
            }
            // Every child is a hairline: draw the parent as a solid block
            // rather than filling it with noise.
            if keep == 0 { return }

            if frames.count - keep >= 2 {
                var merged = LayoutItem(childIndex: -1, size: 0, fileCount: 0)
                for index in keep..<items.count {
                    merged.size &+= items[index].size
                    merged.fileCount &+= items[index].fileCount
                }
                items = Array(items[0..<keep]) + [merged]
                frames = squarify(areas: items.map { Double($0.size) * scale }, in: inner)
            }
        }

        for (index, childFrame) in frames.enumerated() {
            let item = items[index]
            if item.childIndex >= 0 {
                let child = children[item.childIndex]
                place(child, in: childFrame, depth: depth + 1,
                      path: join(path, child.name), options: options, into: &output)
            } else {
                output.append(LaidOutRect(
                    frame: childFrame,
                    depth: depth + 1,
                    size: item.size,
                    kind: .file,
                    flags: [],
                    modifiedEpoch: FileNode.unknownDate,
                    name: "",
                    path: path,
                    aggregatedFileCount: item.fileCount))
            }
        }
    }

    /// One entry per rectangle the parent will contain: either a real child, or
    /// the single aggregate standing in for the tail.
    private struct LayoutItem {
        /// Index into the parent's children, or -1 for the aggregate.
        var childIndex: Int
        var size: UInt64
        /// Files represented — only meaningful for the aggregate.
        var fileCount: Int32
    }

    private static func layoutItems(
        _ children: [FileNode], scale: Double, minimumArea: CGFloat
    ) -> [LayoutItem] {
        let split = aggregationSplit(children, scale: scale, minimumArea: minimumArea)

        var items: [LayoutItem] = []
        items.reserveCapacity(split + 1)
        for index in 0..<split {
            items.append(LayoutItem(
                childIndex: index, size: children[index].size, fileCount: 0))
        }

        // A tail of exactly one is drawn as itself: "…and 1 smaller file" beside
        // the file it replaces is worse than just drawing the file.
        if children.count - split == 1 {
            items.append(LayoutItem(
                childIndex: split, size: children[split].size, fileCount: 0))
        } else if split < children.count {
            var aggregate = LayoutItem(childIndex: -1, size: 0, fileCount: 0)
            for index in split..<children.count {
                aggregate.size &+= children[index].size
                aggregate.fileCount &+= max(children[index].fileCount, 1)
            }
            items.append(aggregate)
        }

        return items
    }

    /// Index of the first child too small to draw on its own. Children are
    /// descending, so everything from there on is also too small.
    private static func aggregationSplit(
        _ children: [FileNode], scale: Double, minimumArea: CGFloat
    ) -> Int {
        let threshold = Double(minimumArea)
        var low = 0
        var high = children.count
        while low < high {
            let mid = (low + high) / 2
            if Double(children[mid].size) * scale >= threshold { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private static func isDescending(_ children: [FileNode]) -> Bool {
        guard children.count > 1 else { return true }
        for index in 1..<children.count where children[index - 1].size < children[index].size {
            return false
        }
        return true
    }

    private static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    // MARK: Squarify

    /// The algorithm itself, on plain areas.
    ///
    /// `areas` must be descending and sum to `rect`'s area. Returns one frame
    /// per area, in the same order.
    ///
    /// Each pass takes the shorter side of what is left and greedily extends a
    /// row along it for as long as doing so *improves* the worst aspect ratio in
    /// that row. Adding an item always makes the row thicker, which helps the
    /// items already in it and hurts the new one; the moment the new item is
    /// hurt more than the others are helped, the row is closed and the leftover
    /// rectangle — which is where the "squarified" guarantee comes from, since
    /// closing against the *short* side keeps the leftover as square as
    /// possible — starts a new one.
    static func squarify(areas: [Double], in rect: CGRect) -> [CGRect] {
        var frames = [CGRect](repeating: .zero, count: areas.count)
        guard !areas.isEmpty, rect.width > 0, rect.height > 0 else { return frames }

        var remaining = rect
        var index = 0

        while index < areas.count {
            // Zero-area items produce empty rectangles. Descending order means
            // once we see one, the rest are zero too.
            guard areas[index] > 0 else {
                for tail in index..<areas.count {
                    frames[tail] = CGRect(origin: remaining.origin, size: .zero)
                }
                break
            }
            guard remaining.width > 0, remaining.height > 0 else {
                for tail in index..<areas.count {
                    frames[tail] = CGRect(origin: remaining.origin, size: .zero)
                }
                break
            }

            let side = Double(min(remaining.width, remaining.height))

            var rowSum = areas[index]
            var rowMin = areas[index]
            var rowMax = areas[index]
            var rowWorst = worstAspectRatio(sum: rowSum, min: rowMin, max: rowMax, side: side)
            var end = index + 1

            while end < areas.count, areas[end] > 0 {
                let area = areas[end]
                let candidateSum = rowSum + area
                let candidateMin = Swift.min(rowMin, area)
                let candidateMax = Swift.max(rowMax, area)
                let candidateWorst = worstAspectRatio(
                    sum: candidateSum, min: candidateMin, max: candidateMax, side: side)

                if candidateWorst > rowWorst { break }

                rowSum = candidateSum
                rowMin = candidateMin
                rowMax = candidateMax
                rowWorst = candidateWorst
                end += 1
            }

            placeRow(areas[index..<end], sum: rowSum,
                     isFinalRow: end == areas.count,
                     remaining: &remaining, into: &frames, at: index)
            index = end
        }

        return frames
    }

    /// Worst (largest) aspect ratio in a row of total area `sum` laid along a
    /// side of length `side`. Straight from the paper:
    ///
    ///     worst = max( side²·max / sum² , sum² / (side²·min) )
    private static func worstAspectRatio(
        sum: Double, min minArea: Double, max maxArea: Double, side: Double
    ) -> Double {
        guard sum > 0, minArea > 0, side > 0 else { return .infinity }
        let sideSquared = side * side
        let sumSquared = sum * sum
        return Swift.max(sideSquared * maxArea / sumSquared, sumSquared / (sideSquared * minArea))
    }

    /// Places one row as a strip against the shorter side and shrinks `remaining`.
    ///
    /// The last item in a strip, and the final row overall, are snapped to the
    /// strip's far edge. Without that, accumulated floating-point error leaves
    /// hairline gaps between rectangles and the laid-out areas no longer sum to
    /// the parent's area — which the tests assert exactly.
    private static func placeRow(
        _ row: ArraySlice<Double>,
        sum: Double,
        isFinalRow: Bool,
        remaining: inout CGRect,
        into frames: inout [CGRect],
        at start: Int
    ) {
        guard sum > 0 else { return }

        // The row runs along whichever side is shorter.
        let horizontal = remaining.width < remaining.height

        if horizontal {
            var thickness = sum / Double(remaining.width)
            if isFinalRow { thickness = Double(remaining.height) }
            thickness = Swift.min(thickness, Double(remaining.height))

            var x = remaining.minX
            for (offset, area) in row.enumerated() {
                let isLast = offset == row.count - 1
                let width = isLast
                    ? Swift.max(0, remaining.maxX - x)
                    : CGFloat(area / thickness)
                frames[start + offset] = CGRect(
                    x: x, y: remaining.minY, width: width, height: CGFloat(thickness))
                x += width
            }

            remaining = CGRect(
                x: remaining.minX,
                y: remaining.minY + CGFloat(thickness),
                width: remaining.width,
                height: Swift.max(0, remaining.height - CGFloat(thickness)))
        } else {
            var thickness = sum / Double(remaining.height)
            if isFinalRow { thickness = Double(remaining.width) }
            thickness = Swift.min(thickness, Double(remaining.width))

            var y = remaining.minY
            for (offset, area) in row.enumerated() {
                let isLast = offset == row.count - 1
                let height = isLast
                    ? Swift.max(0, remaining.maxY - y)
                    : CGFloat(area / thickness)
                frames[start + offset] = CGRect(
                    x: remaining.minX, y: y, width: CGFloat(thickness), height: height)
                y += height
            }

            remaining = CGRect(
                x: remaining.minX + CGFloat(thickness),
                y: remaining.minY,
                width: Swift.max(0, remaining.width - CGFloat(thickness)),
                height: remaining.height)
        }
    }
}
