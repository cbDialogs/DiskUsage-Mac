import SwiftUI
import AppKit

/// SwiftUI bridge to `TreemapView`.
///
/// The view owns its layout rather than receiving rectangles, because only it
/// knows its own bounds. What crosses the boundary is the tree, the focus
/// identity and the display options — and updates are gated on those changing,
/// so a routine SwiftUI re-render does not throw away a valid layout.
struct TreemapContainer: NSViewRepresentable {

    var node: FileNode
    var rootPath: String
    var identity: String
    var options: LayoutOptions
    var colorMode: ColorMode
    var selectedPath: String?

    var onSelect: (LaidOutRect?) -> Void
    var onDrill: (LaidOutRect) -> Void
    var onTrash: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> TreemapView {
        let view = TreemapView(frame: .zero)
        view.delegate = context.coordinator
        view.node = node
        view.rootPath = rootPath
        view.identity = identity
        view.layoutOptions = options
        view.colorMode = colorMode
        view.selectedPath = selectedPath
        return view
    }

    func updateNSView(_ view: TreemapView, context: Context) {
        context.coordinator.parent = self

        if view.identity != identity {
            view.node = node
            view.rootPath = rootPath
            view.identity = identity
        }
        if view.layoutOptions != options { view.layoutOptions = options }
        if view.colorMode != colorMode { view.colorMode = colorMode }
        if view.selectedPath != selectedPath { view.selectedPath = selectedPath }
    }

    @MainActor
    final class Coordinator: TreemapViewDelegate {
        var parent: TreemapContainer
        init(_ parent: TreemapContainer) { self.parent = parent }

        func treemapView(_ view: TreemapView, didSelect rect: LaidOutRect?) {
            parent.onSelect(rect)
        }
        func treemapView(_ view: TreemapView, didDrillInto rect: LaidOutRect) {
            parent.onDrill(rect)
        }
        func treemapView(_ view: TreemapView, didTrash url: URL) {
            parent.onTrash(url)
        }
    }
}
