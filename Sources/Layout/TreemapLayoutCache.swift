import CoreGraphics
import Foundation

/// Memoises `TreemapLayout.layout` across resizes and drill-downs.
///
/// Because the layout is a pure function, caching it is just memoisation on its
/// inputs. The awkward input is the tree itself: `FileNode` is a value type with
/// no identity, and hashing a million-node tree to build a key would cost more
/// than the layout it saves. So the caller supplies an `identity` string that
/// stands for "which tree, focused where" — in practice the scan's identifier
/// plus the drill-down path, both of which the app already tracks.
///
/// Small LRU rather than a single slot so that drilling down and popping back up
/// is instant in both directions.
///
/// Not thread-safe; it belongs to the view that owns it.
final class TreemapLayoutCache {

    struct Key: Hashable {
        var identity: String
        /// Rounded to whole points: a live resize otherwise produces a distinct
        /// key every frame and the cache never hits.
        var width: Int
        var height: Int
        var options: LayoutOptions
    }

    private struct Entry {
        var key: Key
        var rects: [LaidOutRect]
    }

    private var entries: [Entry] = []
    private let capacity: Int

    private(set) var hitCount = 0
    private(set) var missCount = 0

    init(capacity: Int = 8) {
        self.capacity = max(1, capacity)
    }

    /// Layout is always computed at the origin, so scrolling or moving the view
    /// never invalidates it; only a size change does.
    func rects(
        for node: FileNode,
        identity: String,
        size: CGSize,
        rootPath: String,
        options: LayoutOptions = LayoutOptions()
    ) -> [LaidOutRect] {
        let key = Key(
            identity: identity,
            width: Int(size.width.rounded()),
            height: Int(size.height.rounded()),
            options: options)

        if let index = entries.firstIndex(where: { $0.key == key }) {
            hitCount += 1
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.rects
        }

        missCount += 1
        let rects = TreemapLayout.layout(
            node,
            in: CGRect(origin: .zero, size: CGSize(width: key.width, height: key.height)),
            rootPath: rootPath,
            options: options)

        entries.append(Entry(key: key, rects: rects))
        if entries.count > capacity { entries.removeFirst() }
        return rects
    }

    /// Call when a new scan replaces the tree.
    func removeAll() {
        entries.removeAll(keepingCapacity: true)
    }
}
