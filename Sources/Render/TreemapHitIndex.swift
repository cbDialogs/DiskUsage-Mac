import CoreGraphics
import Foundation

/// Uniform-grid spatial index over laid-out rectangles.
///
/// Hover fires on every `mouseMoved`, and a linear scan of 30,000 rectangles per
/// event is exactly the thing the brief rules out. This buckets rectangles into
/// fixed cells so a lookup touches only the handful covering one cell.
///
/// The storage is CSR — one flat `items` array plus per-cell offsets — rather
/// than an array of arrays, so building it is two passes with no per-cell
/// allocation and querying is a contiguous read.
///
/// The insertion count is bounded by the treemap's own structure: each depth
/// level tiles the canvas roughly once, so total cell entries land near
/// `levels × cells` — about 100k for a full-disk map at a 24pt cell, which
/// builds in a few milliseconds and is thrown away on the next layout.
struct TreemapHitIndex {

    private let bounds: CGRect
    private let cellSize: CGFloat
    private let columns: Int
    private let rows: Int
    /// `starts[cell]..<starts[cell + 1]` indexes into `items`.
    private let starts: [Int32]
    private let items: [Int32]

    init(rects: [LaidOutRect], bounds: CGRect, cellSize: CGFloat = 24) {
        self.bounds = bounds
        self.cellSize = max(1, cellSize)
        self.columns = max(1, Int((bounds.width / self.cellSize).rounded(.up)))
        self.rows = max(1, Int((bounds.height / self.cellSize).rounded(.up)))

        let cellCount = columns * rows
        var counts = [Int32](repeating: 0, count: cellCount + 1)

        // Pass one: how many rectangles touch each cell.
        for rect in rects {
            Self.forEachCell(rect.frame, bounds: bounds, cellSize: self.cellSize,
                             columns: columns, rows: rows) { counts[$0 + 1] += 1 }
        }
        for index in 1...cellCount { counts[index] += counts[index - 1] }

        var filled = [Int32](repeating: 0, count: Int(counts[cellCount]))
        var cursor = counts
        for (index, rect) in rects.enumerated() {
            Self.forEachCell(rect.frame, bounds: bounds, cellSize: self.cellSize,
                             columns: columns, rows: rows) { cell in
                filled[Int(cursor[cell])] = Int32(index)
                cursor[cell] += 1
            }
        }

        self.starts = counts
        self.items = filled
    }

    /// Index of the deepest rectangle containing `point`, or nil.
    ///
    /// Deepest wins because the treemap is a hierarchical partition: every
    /// ancestor of a rectangle also contains the point, and the one the user is
    /// pointing at is the innermost. Ties break toward the later rectangle,
    /// which is the one painted on top.
    func hitIndex(at point: CGPoint, in rects: [LaidOutRect]) -> Int? {
        guard bounds.contains(point) else { return nil }

        let column = min(columns - 1, max(0, Int((point.x - bounds.minX) / cellSize)))
        let row = min(rows - 1, max(0, Int((point.y - bounds.minY) / cellSize)))
        let cell = row * columns + column

        var best: Int?
        var bestDepth: Int32 = -1
        for slot in Int(starts[cell])..<Int(starts[cell + 1]) {
            let index = Int(items[slot])
            let candidate = rects[index]
            guard candidate.frame.contains(point) else { continue }
            if candidate.depth >= bestDepth {
                bestDepth = candidate.depth
                best = index
            }
        }
        return best
    }

    var entryCount: Int { items.count }

    private static func forEachCell(
        _ frame: CGRect, bounds: CGRect, cellSize: CGFloat,
        columns: Int, rows: Int, _ body: (Int) -> Void
    ) {
        let clipped = frame.intersection(bounds)
        guard !clipped.isNull, clipped.width >= 0, clipped.height >= 0 else { return }

        let minColumn = min(columns - 1, max(0, Int((clipped.minX - bounds.minX) / cellSize)))
        let maxColumn = min(columns - 1, max(0, Int((clipped.maxX - bounds.minX) / cellSize)))
        let minRow = min(rows - 1, max(0, Int((clipped.minY - bounds.minY) / cellSize)))
        let maxRow = min(rows - 1, max(0, Int((clipped.maxY - bounds.minY) / cellSize)))

        for row in minRow...maxRow {
            let base = row * columns
            for column in minColumn...maxColumn { body(base + column) }
        }
    }
}
