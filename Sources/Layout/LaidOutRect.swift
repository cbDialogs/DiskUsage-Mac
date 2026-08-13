import CoreGraphics
import Foundation

/// One rectangle produced by the layout pass.
///
/// Deliberately self-contained rather than holding a reference back into the
/// tree: the renderer and hit-tester in Milestone 3 walk this array and nothing
/// else, so drawing never chases pointers through a `FileNode` graph.
struct LaidOutRect: Sendable, Equatable {

    var frame: CGRect
    /// 0 for the node the layout was rooted at.
    var depth: Int32
    /// Allocated bytes this rectangle stands for.
    var size: UInt64
    var kind: FileNode.Kind
    var flags: FileNode.Flags
    var modifiedEpoch: Int32
    var name: String
    /// Absolute path, built during descent. Paths are not stored per `FileNode`
    /// (see the note there), so this is where the cost is paid — once per
    /// visible rectangle rather than once per file on the volume, and only when
    /// the layout is recomputed.
    var path: String
    /// Non-zero when this rectangle stands in for that many files that were too
    /// small to draw individually. Zero for ordinary nodes.
    var aggregatedFileCount: Int32

    var isAggregate: Bool { aggregatedFileCount > 0 }

    var isDirectoryLikeKind: Bool { kind == .directory || kind == .bundle }

    var displayName: String {
        guard isAggregate else { return name }
        let count = Int(aggregatedFileCount).formatted(.number)
        return aggregatedFileCount == 1 ? "…and 1 smaller file" : "…and \(count) smaller files"
    }
}

struct LayoutOptions: Hashable, Sendable {

    /// Sibling rectangles smaller than this are merged into a single aggregate
    /// rectangle instead of being drawn individually. 2×2 points.
    var minimumRectArea: CGFloat = 4

    /// A rectangle narrower than this in either dimension is drawn as a solid
    /// block rather than being subdivided further.
    var minimumRecursionSide: CGFloat = 2

    /// Trailing siblings thinner than this in either dimension are merged into
    /// the aggregate rectangle even though their *area* cleared
    /// `minimumRectArea`. Area alone is a poor proxy for visibility: a 40×0.1
    /// rectangle has ten times the minimum area and is still a hairline.
    var minimumVisibleSide: CGFloat = 1

    /// Inset applied to a directory's rectangle before its children are placed,
    /// which is what makes nesting visible and guarantees children are strictly
    /// inside their parent.
    var nestingInset: CGFloat = 1

    /// When false, `.app` and `.photoslibrary` are drawn as single blocks.
    /// Toggling this needs no rescan — Milestone 1 retains bundle children.
    var descendIntoBundles = false

    /// Backstop against pathological nesting; real trees run to about 40.
    var maximumDepth: Int32 = 64

    init() {}
}
