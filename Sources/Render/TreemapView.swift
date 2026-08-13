import AppKit
import CoreGraphics

@MainActor
protocol TreemapViewDelegate: AnyObject {
    func treemapView(_ view: TreemapView, didSelect rect: LaidOutRect?)
    func treemapView(_ view: TreemapView, didDrillInto rect: LaidOutRect)
    func treemapView(_ view: TreemapView, didTrash url: URL)
}

/// Core Graphics treemap renderer.
///
/// Two things drive the design:
///
/// **Everything paints into one layer.** SwiftUI would want a view per
/// rectangle and 30,000 of those is not a thing that renders; this is a single
/// `draw(_:)` into a single layer-backed view.
///
/// **The map is painted once into an image, not once per event.** Hover fires on
/// every mouse move, and repainting 30,000 rectangles at that rate is wasteful
/// even when each paint is only a few milliseconds. The map is rendered to a
/// `CGImage` whenever the layout, size, colour mode or appearance changes;
/// `draw(_:)` blits that and paints only the highlight and tooltip on top, which
/// keeps mouse tracking effectively free.
final class TreemapView: NSView {

    weak var delegate: TreemapViewDelegate?

    // MARK: Inputs

    var node: FileNode? { didSet { invalidateLayout() } }
    var rootPath: String = "" { didSet { invalidateLayout() } }
    /// Identifies "which tree, focused where" for the layout cache.
    var identity: String = "" { didSet { invalidateLayout() } }
    var layoutOptions = LayoutOptions() { didSet { invalidateLayout() } }
    var colorMode: ColorMode = .fileType { didSet { invalidateImage() } }
    var selectedPath: String? { didSet { needsDisplay = true } }

    // MARK: Derived state

    private let layoutCache = TreemapLayoutCache()
    private let classifier = FileCategoryClassifier()

    private var rects: [LaidOutRect] = []
    private var fillIndices: [Int] = []
    private var categories: [FileCategory] = []
    /// Rect indices ordered by depth then fill, so the renderer can batch by
    /// colour without breaking painter's order — every rectangle at a given
    /// depth is disjoint from its peers, so only depth ordering matters.
    private var drawOrder: [Int32] = []
    private var hitIndex: TreemapHitIndex?

    private var baseImage: CGImage?
    private var baseImageKey: ImageKey?
    /// Reused across renders: the backing store for a full-window map is ~15 MB,
    /// and reallocating it on every mode or appearance change is most of the
    /// raster cost.
    private var bitmapContext: CGContext?
    private var bitmapSize: (width: Int, height: Int)?

    private var hoverIndex: Int?
    private var trackingAreaRef: NSTrackingArea?

    private struct ImageKey: Equatable {
        var identity: String
        var width: Int
        var height: Int
        var scale: CGFloat
        var mode: ColorMode
        var dark: Bool
        var options: LayoutOptions
    }

    // MARK: Setup

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemColorsChanged),
            name: NSColor.systemColorsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Top-left origin, matching the layout's own coordinate sense and SwiftUI's.
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    @objc private func systemColorsChanged() {
        invalidateImage()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateImage()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        invalidateLayout()
    }

    private func invalidateLayout() {
        rects = []
        // The old image is deliberately kept: during a live resize it is
        // stretched as a placeholder rather than re-rendered per frame.
        baseImageKey = nil
        needsDisplay = true
    }

    private func invalidateImage() {
        baseImageKey = nil
        needsDisplay = true
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        invalidateLayout()
    }

    // MARK: Layout

    private func rebuildLayoutIfNeeded() {
        guard let node, !bounds.isEmpty else { return }
        guard rects.isEmpty else { return }

        rects = layoutCache.rects(
            for: node, identity: identity, size: bounds.size,
            rootPath: rootPath, options: layoutOptions)

        categories = rects.map { classifier.category(for: $0) }

        let now = Int32(Date().timeIntervalSinceReferenceDate)
        let maximumDepth = rects.reduce(Int32(0)) { Swift.max($0, $1.depth) }
        fillIndices = zip(rects, categories).map {
            TreemapPalette.fillIndex(for: $0, category: $1, mode: colorMode,
                                     referenceEpoch: now, maximumDepth: maximumDepth)
        }

        drawOrder = Array(Int32(0)..<Int32(rects.count))
        drawOrder.sort { lhs, rhs in
            let left = rects[Int(lhs)], right = rects[Int(rhs)]
            if left.depth != right.depth { return left.depth < right.depth }
            return fillIndices[Int(lhs)] < fillIndices[Int(rhs)]
        }

        hitIndex = TreemapHitIndex(rects: rects, bounds: bounds)
        hoverIndex = nil
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        let dark = effectiveAppearance.bestMatch(
            from: [.aqua, .darkAqua]) == .darkAqua
        let palette = TreemapPalette.resolved(dark: dark)

        context.setFillColor(palette.canvasBackground)
        context.fill(bounds)

        // Re-laying out and re-rasterising a million-node tree on every frame of
        // a window drag is not worth it. Stretch the last good image instead and
        // render properly once the drag ends.
        if inLiveResize, let baseImage {
            blit(baseImage, into: context)
            return
        }

        rebuildLayoutIfNeeded()
        guard !rects.isEmpty else { return }

        let scale = window?.backingScaleFactor ?? 2
        let key = ImageKey(
            identity: identity, width: Int(bounds.width.rounded()),
            height: Int(bounds.height.rounded()), scale: scale,
            mode: colorMode, dark: dark, options: layoutOptions)

        if baseImageKey != key {
            baseImage = renderBaseImage(palette: palette, scale: scale)
            baseImageKey = key
        }
        if let baseImage {
            blit(baseImage, into: context)
        }

        drawHighlights(in: context, palette: palette)
        drawTooltip(in: context, palette: palette)
    }

    /// Renders the map without a window. Used by tests and by the offscreen
    /// preview harness, and it is the same code path `draw(_:)` uses — a
    /// snapshot that rendered differently from the view would be worthless.
    func snapshotImage(dark: Bool, scale: CGFloat = 2) -> CGImage? {
        rebuildLayoutIfNeeded()
        guard !rects.isEmpty else { return nil }
        return renderBaseImage(palette: TreemapPalette.resolved(dark: dark), scale: scale)
    }

    /// Blits the cached map, undoing this view's flip for the duration.
    ///
    /// `renderBaseImage` already mirrors its bitmap context so that layout
    /// coordinates — which run top-down — land correctly, and the image it
    /// produces is the right way up. But `isFlipped` is true here, so the view's
    /// CTM has an inverted Y axis, and `CGContext.draw(_:in:)` honours it: the
    /// image would be mirrored a second time and land upside down.
    ///
    /// That is not a cosmetic bug. The hover highlight, the selection ring and
    /// hit-testing all work directly in layout coordinates and stay correct, so
    /// a double flip leaves the *picture* disagreeing with everything drawn on
    /// top of it — hover the lower half and the highlight lands on a rectangle
    /// that appears in the upper half. A treemap has no inherent "up", which is
    /// exactly why this survived being looked at: the map is equally plausible
    /// either way round, and only the interaction gives it away.
    private func blit(_ image: CGImage, into context: CGContext) {
        context.saveGState()
        context.translateBy(x: 0, y: bounds.minY + bounds.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: bounds)
        context.restoreGState()
    }

    private func renderBaseImage(palette: TreemapPalette.Resolved, scale: CGFloat) -> CGImage? {
        let pixelWidth = Int((bounds.width * scale).rounded())
        let pixelHeight = Int((bounds.height * scale).rounded())
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }

        let context: CGContext
        if let cached = bitmapContext, bitmapSize?.width == pixelWidth,
           bitmapSize?.height == pixelHeight {
            context = cached
            context.resetClip()
            context.setBlendMode(.copy)
        } else {
            guard let fresh = CGContext(
                data: nil, width: pixelWidth, height: pixelHeight,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            context = fresh
            bitmapContext = fresh
            bitmapSize = (pixelWidth, pixelHeight)
        }

        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: scale, y: scale)
        // The bitmap has a bottom-left origin; the view is flipped. Mirroring
        // here means every frame from the layout can be used as-is.
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)

        context.setFillColor(palette.canvasBackground)
        context.fill(CGRect(origin: .zero, size: bounds.size))

        context.setBlendMode(.normal)
        drawFills(in: context, palette: palette)
        drawCapacityHatching(in: context, palette: palette)
        drawFolderOutlines(in: context, palette: palette)

        return context.makeImage()
    }

    /// Batched fills: rectangles are visited in depth order, and within a depth
    /// every run sharing a fill colour goes out as one `fill(_:)` call. That
    /// turns ~30,000 individual fills into a few dozen.
    ///
    /// Directories are filled even though their children cover everything but a
    /// 1pt border, which sounds wasteful — on a real tree the fills total ~700%
    /// of the canvas. Painting only the border rings instead was tried and
    /// measured *slower* (60ms against 56ms): stroking several thousand
    /// rectangles costs more than the overdraw it avoids. The raster is ~37ms
    /// either way, and since it is cached and only redone on a discrete user
    /// action, the simpler code wins.
    private func drawFills(in context: CGContext, palette: TreemapPalette.Resolved) {
        var batch: [CGRect] = []
        batch.reserveCapacity(512)

        var runStart = 0
        while runStart < drawOrder.count {
            let first = Int(drawOrder[runStart])
            let depth = rects[first].depth
            let fill = fillIndices[first]

            var runEnd = runStart
            while runEnd < drawOrder.count {
                let index = Int(drawOrder[runEnd])
                if rects[index].depth != depth || fillIndices[index] != fill { break }
                runEnd += 1
            }

            batch.removeAll(keepingCapacity: true)
            for slot in runStart..<runEnd {
                let frame = rects[Int(drawOrder[slot])].frame
                // Sub-pixel slivers cost a fill each and cannot be seen.
                if frame.width > 0.05 && frame.height > 0.05 { batch.append(frame) }
            }

            if !batch.isEmpty {
                context.setFillColor(color(forFill: fill, palette: palette))
                context.fill(batch)
            }
            runStart = runEnd
        }
    }

    private func color(forFill index: Int, palette: TreemapPalette.Resolved) -> CGColor {
        if index == TreemapPalette.freeSpaceFillIndex { return palette.freeSpaceFill }
        if index == TreemapPalette.unaccountedFillIndex { return palette.unaccountedFill }
        if index < 0 {
            // Directories in a sequential mode: neutral, so the ramp reads as
            // one scale rather than competing with structural colour.
            return palette.categoryFills[Int(FileCategory.folder.rawValue)]
        }
        switch colorMode {
        case .fileType:
            return palette.categoryFills[min(index, palette.categoryFills.count - 1)]
        case .depth, .modificationAge:
            return palette.sequentialFills[min(index, palette.sequentialFills.count - 1)]
        }
    }

    /// Hatches the synthetic capacity regions.
    ///
    /// Texture rather than another colour: free space is not a seventh file
    /// type, and giving it a hue would put it in competition with the six that
    /// carry meaning. Hatching also survives colour-vision differences and
    /// greyscale printing, which is the reason the palette guidance keeps a
    /// texture fill in reserve for exactly this case. The two regions run at
    /// opposite angles so they stay distinguishable from each other.
    private func drawCapacityHatching(in context: CGContext, palette: TreemapPalette.Resolved) {
        for rect in rects {
            let isFree = rect.flags.contains(.freeSpace)
            let isUnaccounted = rect.flags.contains(.unaccounted)
            guard isFree || isUnaccounted else { continue }
            guard rect.frame.width > 2, rect.frame.height > 2 else { continue }

            context.saveGState()
            context.clip(to: rect.frame)
            context.setStrokeColor(isFree ? palette.freeSpaceHatch : palette.unaccountedHatch)
            context.setLineWidth(1)

            let frame = rect.frame
            let spacing: CGFloat = 8
            let path = CGMutablePath()
            var x = frame.minX - frame.height
            while x < frame.maxX {
                if isFree {
                    path.move(to: CGPoint(x: x, y: frame.minY))
                    path.addLine(to: CGPoint(x: x + frame.height, y: frame.maxY))
                } else {
                    path.move(to: CGPoint(x: x, y: frame.maxY))
                    path.addLine(to: CGPoint(x: x + frame.height, y: frame.minY))
                }
                x += spacing
            }
            context.addPath(path)
            context.strokePath()
            context.restoreGState()
        }
    }

    /// Heavier outlines at shallow depths so the top-level structure reads at a
    /// glance; the 1pt nesting gap the layout leaves does the rest.
    private func drawFolderOutlines(in context: CGContext, palette: TreemapPalette.Resolved) {
        for depth in Int32(0)...3 {
            let width: CGFloat = depth == 0 ? 0 : max(0.5, 2.5 - CGFloat(depth) * 0.6)
            guard width > 0 else { continue }

            let path = CGMutablePath()
            var found = false
            for rect in rects where rect.depth == depth && rect.isDirectoryLikeKind {
                guard rect.frame.width > 2, rect.frame.height > 2 else { continue }
                path.addRect(rect.frame.insetBy(dx: width / 2, dy: width / 2))
                found = true
            }
            guard found else { continue }

            context.setStrokeColor(depth <= 1 ? palette.folderStroke : palette.hairlineStroke)
            context.setLineWidth(width)
            context.addPath(path)
            context.strokePath()
        }
    }

    private func drawHighlights(in context: CGContext, palette: TreemapPalette.Resolved) {
        if let selectedPath, let rect = rects.first(where: { $0.path == selectedPath && !$0.isAggregate }) {
            context.setStrokeColor(palette.accent)
            context.setLineWidth(2.5)
            context.stroke(rect.frame.insetBy(dx: 1.25, dy: 1.25))
        }

        if let hoverIndex, hoverIndex < rects.count {
            let frame = rects[hoverIndex].frame
            context.setFillColor(CGColor(gray: palette.isDark ? 1 : 0, alpha: 0.12))
            context.fill(frame)
            context.setStrokeColor(palette.accent)
            context.setLineWidth(1.5)
            context.stroke(frame.insetBy(dx: 0.75, dy: 0.75))
        }
    }

    // MARK: Tooltip

    /// Drawn rather than handed to `NSView.toolTip`, which has an appearance
    /// delay tuned for controls and feels broken when sweeping across a map.
    ///
    /// This is also the "relief" the palette requires: two of the six fills sit
    /// below 3:1 against the surface, which obliges visible labelling.
    private func drawTooltip(in context: CGContext, palette: TreemapPalette.Resolved) {
        guard let hoverIndex, hoverIndex < rects.count,
              let cursor = lastMouseLocation else { return }
        let rect = rects[hoverIndex]

        let isSynthetic = rect.flags.contains(.freeSpace) || rect.flags.contains(.unaccounted)
        let title = rect.isAggregate ? rect.displayName : (isSynthetic ? rect.name : rect.path)
        let category = categories[hoverIndex]
        let detail: String
        if rect.isAggregate {
            detail = Formatting.bytes(rect.size) + " total"
        } else if rect.flags.contains(.freeSpace) {
            detail = Formatting.bytes(rect.size) + " available"
        } else if rect.flags.contains(.unaccounted) {
            detail = Formatting.bytes(rect.size) + " · snapshots, unreadable folders, other volumes"
        } else {
            detail = "\(Formatting.bytes(rect.size)) · \(category.label)"
        }

        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: palette.tooltipPrimaryText,
        ]
        let detailAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: palette.tooltipSecondaryText,
        ]

        let titleString = NSAttributedString(string: title, attributes: titleAttributes)
        let detailString = NSAttributedString(string: detail, attributes: detailAttributes)

        let maxWidth: CGFloat = 460
        let titleSize = titleString.boundingRect(
            with: NSSize(width: maxWidth, height: 40),
            options: [.usesLineFragmentOrigin]).size
        let detailSize = detailString.size()

        let padding: CGFloat = 8
        let boxWidth = min(maxWidth, max(titleSize.width, detailSize.width)) + padding * 2
        let boxHeight = titleSize.height + detailSize.height + padding * 2 + 2

        var origin = CGPoint(x: cursor.x + 14, y: cursor.y + 18)
        if origin.x + boxWidth > bounds.maxX { origin.x = cursor.x - boxWidth - 10 }
        if origin.y + boxHeight > bounds.maxY { origin.y = cursor.y - boxHeight - 10 }
        origin.x = max(bounds.minX + 2, origin.x)
        origin.y = max(bounds.minY + 2, origin.y)

        let box = CGRect(origin: origin, size: CGSize(width: boxWidth, height: boxHeight))
        let rounded = CGPath(roundedRect: box, cornerWidth: 6, cornerHeight: 6, transform: nil)

        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -1), blur: 6,
                          color: CGColor(gray: 0, alpha: 0.28))
        context.setFillColor(palette.tooltipBackground)
        context.addPath(rounded)
        context.fillPath()
        context.restoreGState()

        context.setStrokeColor(palette.tooltipBorder)
        context.setLineWidth(1)
        context.addPath(rounded)
        context.strokePath()

        titleString.draw(with: CGRect(
            x: box.minX + padding, y: box.minY + padding,
            width: boxWidth - padding * 2, height: titleSize.height),
            options: [.usesLineFragmentOrigin])
        detailString.draw(at: CGPoint(
            x: box.minX + padding, y: box.minY + padding + titleSize.height + 2))
    }

    // MARK: Mouse

    private var lastMouseLocation: CGPoint?

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        lastMouseLocation = nil
        if hoverIndex != nil { hoverIndex = nil; needsDisplay = true }
    }

    private func updateHover(at point: CGPoint) {
        rebuildLayoutIfNeeded()
        lastMouseLocation = point
        let found = hitIndex?.hitIndex(at: point, in: rects)
        // Always redraw while inside: the tooltip follows the cursor even when
        // the rectangle under it has not changed.
        hoverIndex = found
        needsDisplay = true
    }

    /// Drives hover state without a mouse.
    ///
    /// Exists so the hover highlight and tooltip — which are painted in
    /// `draw(_:)` on top of the cached map, and so are invisible to
    /// `snapshotImage` — can be exercised by tests and captured by the
    /// documentation renderer.
    func previewHover(at point: CGPoint) {
        updateHover(at: point)
    }

    override func mouseDown(with event: NSEvent) {
        rebuildLayoutIfNeeded()
        let point = convert(event.locationInWindow, from: nil)
        guard let index = hitIndex?.hitIndex(at: point, in: rects) else {
            delegate?.treemapView(self, didSelect: nil)
            return
        }
        let rect = rects[index]
        if event.clickCount >= 2 {
            guard rect.isDirectoryLikeKind, !rect.isAggregate else { return }
            delegate?.treemapView(self, didDrillInto: rect)
        } else {
            delegate?.treemapView(self, didSelect: rect)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        rebuildLayoutIfNeeded()
        let point = convert(event.locationInWindow, from: nil)
        guard let index = hitIndex?.hitIndex(at: point, in: rects) else { return nil }
        let rect = rects[index]
        guard !rect.isAggregate,
              !rect.flags.contains(.freeSpace), !rect.flags.contains(.unaccounted) else { return nil }

        delegate?.treemapView(self, didSelect: rect)

        let menu = NSMenu()
        menu.addItem(withTitle: rect.name.isEmpty ? rect.path : rect.name,
                     action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())

        let reveal = NSMenuItem(title: "Reveal in Finder",
                                action: #selector(revealInFinder(_:)), keyEquivalent: "")
        reveal.target = self
        reveal.representedObject = rect.path
        menu.addItem(reveal)

        let copy = NSMenuItem(title: "Copy Path",
                              action: #selector(copyPath(_:)), keyEquivalent: "")
        copy.target = self
        copy.representedObject = rect.path
        menu.addItem(copy)

        menu.addItem(.separator())

        let trash = NSMenuItem(title: "Move to Trash",
                               action: #selector(moveToTrash(_:)), keyEquivalent: "")
        trash.target = self
        trash.representedObject = rect.path
        menu.addItem(trash)

        return menu
    }

    @objc private func revealInFinder(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func copyPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    /// Always `recycle`, never `unlink`. The Trash is recoverable and Finder
    /// records where the item came from; an unlink on a disk tool would be an
    /// unrecoverable delete one double-click away from a hover.
    @objc private func moveToTrash(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        let url = URL(fileURLWithPath: path)
        // The completion handler is not main-actor isolated, so hop before
        // touching the view or its delegate.
        NSWorkspace.shared.recycle([url]) { _, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    if let window = self.window {
                        NSAlert(error: error).beginSheetModal(for: window)
                    }
                    return
                }
                self.delegate?.treemapView(self, didTrash: url)
            }
        }
    }
}
