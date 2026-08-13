import Foundation
import Observation

/// Presentation state for a finished scan: where the user has drilled to, what
/// is filtered, how the map is coloured, and what is selected.
///
/// Drill-down is stored as a *route* of names rather than a `FileNode`, so it
/// survives a rescan and keys the layout cache cheaply.
@MainActor
@Observable
final class ViewerModel {

    /// What the treemap and the sidebar agree is selected. A value rather than a
    /// `LaidOutRect` so the sidebar can originate a selection too, and so it
    /// survives a relayout.
    struct Selection: Equatable {
        var path: String
        var name: String
        var size: UInt64
        var isAggregate: Bool

        init(path: String, name: String, size: UInt64, isAggregate: Bool = false) {
            self.path = path
            self.name = name
            self.size = size
            self.isAggregate = isAggregate
        }

        init(_ rect: LaidOutRect) {
            self.init(path: rect.path,
                      name: rect.isAggregate ? rect.displayName : rect.name,
                      size: rect.size,
                      isAggregate: rect.isAggregate)
        }
    }

    var result: ScanResult?
    private(set) var focusRoute: [String] = []

    var colorMode: ColorMode = .fileType
    var descendIntoBundles = false {
        didSet { layoutOptions.descendIntoBundles = descendIntoBundles }
    }
    private(set) var layoutOptions = LayoutOptions()

    var filter = TreeFilter.Criteria()
    var showsFreeSpace = true

    var selection: Selection?
    /// Set when something is trashed: sizes on screen are stale until a rescan.
    var hasStaleContent = false

    private(set) var volume: VolumeInfo?
    private(set) var scanRootIsVolumeRoot = false

    func adopt(_ result: ScanResult) {
        self.result = result
        focusRoute = []
        selection = nil
        hasStaleContent = false
        filter = TreeFilter.Criteria()

        if let (info, isRoot) = VolumeInventory.capacity(forScanRoot: result.rootPath) {
            volume = info
            scanRootIsVolumeRoot = isRoot
        } else {
            volume = nil
            scanRootIsVolumeRoot = false
        }
    }

    // MARK: Focus

    /// The scanned subtree, before filtering or synthetic nodes.
    var focusedNode: FileNode? {
        result?.root.node(at: focusRoute)
    }

    var focusedPath: String {
        guard let result else { return "" }
        return focusRoute.reduce(into: result.rootPath) { partial, component in
            partial = partial.hasSuffix("/") ? partial + component : partial + "/" + component
        }
    }

    /// What actually gets laid out: filtered, and at the top of a volume scan,
    /// padded out to the volume's capacity.
    var displayNode: FileNode? {
        guard let focused = focusedNode else { return nil }
        let filtered = TreeFilter.apply(filter, to: focused)
            ?? FileNode(name: focused.name, size: 0, kind: focused.kind)
        guard showsCapacityContext else { return filtered }
        return padToCapacity(filtered)
    }

    /// Free space is only drawn at the root of a volume scan, and only when no
    /// filter is narrowing the view — the proportions it implies are about the
    /// whole volume, and neither a subfolder nor a filtered subset is that.
    var showsCapacityContext: Bool {
        showsFreeSpace && focusRoute.isEmpty && scanRootIsVolumeRoot
            && !filter.isActive && (volume?.totalCapacity ?? 0) > 0
    }

    /// Space the volume calls used that the scan could not attribute to a file:
    /// APFS snapshots, directories that needed Full Disk Access, other volumes
    /// in the same group. Drawing it is the honest alternative to letting the
    /// scanned total silently disagree with the volume's own accounting.
    var unaccountedBytes: UInt64 {
        guard let volume, let focused = focusedNode else { return 0 }
        let scanned = focused.size
        return volume.usedCapacity > scanned ? volume.usedCapacity - scanned : 0
    }

    private func padToCapacity(_ node: FileNode) -> FileNode {
        guard let volume else { return node }

        var children = node.children
        let unaccounted = unaccountedBytes
        if unaccounted > 0 {
            children.append(FileNode(
                name: "Unscanned or unreadable", size: unaccounted,
                kind: .other, flags: [.unaccounted]))
        }
        if volume.availableCapacity > 0 {
            children.append(FileNode(
                name: "Free space", size: volume.availableCapacity,
                kind: .other, flags: [.freeSpace]))
        }
        children.sort { $0.size > $1.size }

        var padded = node
        padded.children = children
        padded.size = children.reduce(UInt64(0)) { $0 &+ $1.size }
        return padded
    }

    /// Largest items in the current view. Synthetic capacity nodes are included
    /// because at the top of a volume "Free space" genuinely is one of the
    /// biggest things on screen and omitting it would look like a bug.
    func largestItems(limit: Int = 20) -> [FileNode] {
        Array((displayNode?.children ?? []).prefix(limit))
    }

    // MARK: Navigation

    struct Crumb: Identifiable {
        var id: Int
        var name: String
    }

    var breadcrumbs: [Crumb] {
        guard let result else { return [] }
        var crumbs = [Crumb(id: 0, name: displayRootName(result.rootPath))]
        for (index, name) in focusRoute.enumerated() {
            crumbs.append(Crumb(id: index + 1, name: name))
        }
        return crumbs
    }

    func drill(into rect: LaidOutRect) {
        guard rect.isDirectoryLikeKind, !rect.isAggregate else { return }
        drill(toChildNamed: rect.path)
    }

    /// Drill in by absolute path, so the sidebar and the map share one route.
    func drill(toChildNamed absolutePath: String) {
        guard let result else { return }
        let base = focusedPath
        guard absolutePath.hasPrefix(base) else { return }
        let remainder = absolutePath.dropFirst(base.count)
            .split(separator: "/").map(String.init)
        guard !remainder.isEmpty else { return }
        let candidate = focusRoute + remainder
        guard let target = result.root.node(at: candidate), target.isDirectoryLike else { return }
        focusRoute = candidate
        selection = nil
    }

    func navigate(toCrumb id: Int) {
        guard id <= focusRoute.count else { return }
        focusRoute = Array(focusRoute.prefix(id))
        selection = nil
    }

    func goUp() {
        guard !focusRoute.isEmpty else { return }
        focusRoute.removeLast()
        selection = nil
    }

    func path(forChild name: String) -> String {
        let base = focusedPath
        return base.hasSuffix("/") ? base + name : base + "/" + name
    }

    // MARK: Cache key

    /// Layout-cache key: which scan, focused where, filtered how. Every input
    /// that changes the geometry has to appear here or a stale layout is served.
    var identity: String {
        guard let result else { return "none" }
        return [
            result.id.uuidString,
            focusRoute.joined(separator: "/"),
            String(filter.minimumSize),
            filter.trimmedText,
            showsCapacityContext ? "cap" : "-",
        ].joined(separator: "|")
    }

    private func displayRootName(_ path: String) -> String {
        if path == "/" { return volume?.name ?? "Macintosh HD" }
        return (path as NSString).lastPathComponent
    }
}
