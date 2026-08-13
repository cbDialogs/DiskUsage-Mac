import SwiftUI
import AppKit

struct ContentView: View {
    @State private var scanner = ScanModel()
    @State private var viewer = ViewerModel()
    @State private var root = URL(fileURLWithPath: NSHomeDirectory())
    @State private var volumes: [VolumeInfo] = []
    @State private var permissionDismissed = false
    @State private var filterText = ""
    @State private var minimumSizeMB: Double = 0

    var body: some View {
        NavigationSplitView {
            if case .finished = scanner.state {
                SidebarView(viewer: viewer)
                    .navigationSplitViewColumnWidth(min: 220, ideal: 265, max: 380)
            } else {
                Color.clear
            }
        } detail: {
            VStack(spacing: 0) {
                if shouldOfferFullDiskAccess { PermissionBanner(onDismiss: { permissionDismissed = true }) }
                if viewer.hasStaleContent { staleBanner }
                content
            }
        }
        .toolbar { toolbarContent }
        .task { volumes = VolumeInventory.mounted() }
        .onChange(of: scanner.state.finishedResult?.id) { _, _ in
            if let result = scanner.state.finishedResult {
                viewer.adopt(result)
                filterText = ""
                minimumSizeMB = 0
            }
        }
        .onChange(of: filterText) { _, new in viewer.filter.text = new }
        .onChange(of: minimumSizeMB) { _, new in
            viewer.filter.minimumSize = UInt64(new * 1_000_000)
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { viewer.goUp() } label: { Image(systemName: "chevron.left") }
                .disabled(viewer.focusRoute.isEmpty || !isShowingMap)
                .help("Back to enclosing folder")
        }

        if isShowingMap {
            ToolbarItem(placement: .principal) { BreadcrumbBar(viewer: viewer) }

            ToolbarItem {
                Picker("Colour", selection: $viewer.colorMode) {
                    ForEach(ColorMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .help("What the colours mean")
            }

            ToolbarItem {
                FilterField(text: $filterText, minimumSizeMB: $minimumSizeMB)
            }
        }

        ToolbarItem {
            Menu {
                if isShowingMap {
                    Toggle("Descend into bundles", isOn: $viewer.descendIntoBundles)
                    Toggle("Show free space", isOn: $viewer.showsFreeSpace)
                        .disabled(!viewer.scanRootIsVolumeRoot)
                    Divider()
                }
                Button("Choose Folder…") { chooseFolder() }
                ForEach(volumes) { volume in
                    Button("Scan \(volume.name)") { start(volume.url) }
                }
                if viewer.result != nil {
                    Divider()
                    Button("Rescan") { start(root) }
                    Button("New Scan…") { scanner.reset() }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    private var isShowingMap: Bool {
        if case .finished = scanner.state { return viewer.displayNode != nil }
        return false
    }

    // MARK: Body

    @ViewBuilder
    private var content: some View {
        switch scanner.state {
        case .idle:
            VolumePickerView(volumes: volumes, onScan: start, onChooseFolder: chooseFolder)

        case .scanning(let progress):
            ScanProgressView(progress: progress) { scanner.cancel() }

        case .failed(let message):
            MessageView(symbol: "exclamationmark.triangle", title: "Scan failed", detail: message)

        case .cancelled:
            MessageView(symbol: "xmark.circle", title: "Scan cancelled",
                        detail: "Choose a volume or folder to start again.")

        case .finished:
            if let node = viewer.displayNode {
                VStack(spacing: 0) {
                    TreemapContainer(
                        node: node,
                        rootPath: viewer.focusedPath,
                        identity: viewer.identity,
                        options: viewer.layoutOptions,
                        colorMode: viewer.colorMode,
                        selectedPath: viewer.selection?.path,
                        onSelect: { viewer.selection = $0.map(ViewerModel.Selection.init) },
                        onDrill: { viewer.drill(into: $0) },
                        onTrash: { _ in viewer.hasStaleContent = true })
                    StatusBar(viewer: viewer)
                }
            } else {
                MessageView(symbol: "line.3.horizontal.decrease.circle",
                            title: "Nothing matches",
                            detail: "No items in this folder match the current filter.")
            }
        }
    }

    private var shouldOfferFullDiskAccess: Bool {
        guard !permissionDismissed, !FullDiskAccess.isGranted else { return false }
        if case .scanning = scanner.state { return false }
        return true
    }

    private var staleBanner: some View {
        Banner(symbol: "arrow.clockwise.circle", tint: .yellow,
               message: "An item was moved to the Trash. Sizes are out of date until you rescan.") {
            Button("Rescan") { start(root) }
        }
    }

    // MARK: Actions

    private func start(_ url: URL) {
        root = url
        scanner.start(root: url)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan"
        if panel.runModal() == .OK, let url = panel.url { start(url) }
    }
}

// MARK: - Permission banner

/// Without Full Disk Access the scan silently under-reports: `~/Library`,
/// other users' folders and most of `/Library` come back empty. Saying so, with
/// the one button that fixes it, beats letting the totals quietly lie.
private struct PermissionBanner: View {
    var onDismiss: () -> Void

    var body: some View {
        Banner(symbol: "lock.circle", tint: .orange,
               message: "Without Full Disk Access, folders like ~/Library are unreadable "
                        + "and totals will be too low.") {
            Button("Open Settings…") { FullDiskAccess.openSettings() }
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
        }
    }
}

private struct Banner<Actions: View>: View {
    var symbol: String
    var tint: Color
    var message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(message)
            Spacer()
            actions
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(tint.opacity(0.16))
        .overlay(alignment: .bottom) { Divider() }
    }
}

// MARK: - Filter

private struct FilterField: View {
    @Binding var text: String
    @Binding var minimumSizeMB: Double

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(minimumSizeMB > 0 || !text.isEmpty
                                 ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            TextField("Name or .ext", text: $text)
                .textFieldStyle(.roundedBorder)
                .frame(width: 130)
            Menu {
                Picker("Hide items under", selection: $minimumSizeMB) {
                    Text("No minimum").tag(0.0)
                    Text("1 MB").tag(1.0)
                    Text("10 MB").tag(10.0)
                    Text("100 MB").tag(100.0)
                    Text("1 GB").tag(1000.0)
                }
                .pickerStyle(.inline)
            } label: {
                Text(minimumSizeMB > 0 ? "≥ \(Formatting.bytes(UInt64(minimumSizeMB * 1_000_000)))"
                                       : "Any size")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .help("Filter by name or extension, and hide items below a size")
    }
}

// MARK: - Breadcrumbs

private struct BreadcrumbBar: View {
    @Bindable var viewer: ViewerModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(viewer.breadcrumbs) { crumb in
                    if crumb.id > 0 {
                        Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                    }
                    Button(crumb.name) { viewer.navigate(toCrumb: crumb.id) }
                        .buttonStyle(.accessoryBar)
                        .disabled(crumb.id == viewer.breadcrumbs.count - 1)
                }
            }
            .padding(.horizontal, 4)
        }
        .frame(minWidth: 160, maxWidth: 420)
    }
}

// MARK: - Status bar

private struct StatusBar: View {
    var viewer: ViewerModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 14) {
            if let selection = viewer.selection {
                Text(selection.name).fontWeight(.medium).lineLimit(1)
                Text(Formatting.bytes(selection.size))
                    .monospacedDigit().foregroundStyle(.secondary)
            } else if let node = viewer.displayNode {
                Text(Formatting.bytes(node.size)).monospacedDigit()
                Text("\(Formatting.count(Int(node.fileCount))) files").foregroundStyle(.secondary)
            }

            Spacer()

            Legend(colorScheme: colorScheme,
                   mode: viewer.colorMode,
                   showsCapacity: viewer.showsCapacityContext)
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

/// Identity is never colour alone: every hue is named here, the sidebar lists
/// each item in text, and the hover tooltip names individual files.
private struct Legend: View {
    var colorScheme: ColorScheme
    var mode: ColorMode
    var showsCapacity: Bool

    var body: some View {
        let palette = TreemapPalette.resolved(dark: colorScheme == .dark)
        HStack(spacing: 10) {
            switch mode {
            case .fileType:
                ForEach(FileCategory.colourful, id: \.rawValue) { category in
                    swatch(Color(cgColor: palette.categoryFills[Int(category.rawValue)]),
                           category.label)
                }
            case .depth, .modificationAge:
                Text(mode == .depth ? "shallow" : "recent").foregroundStyle(.secondary)
                HStack(spacing: 1) {
                    ForEach(0..<palette.sequentialFills.count, id: \.self) { step in
                        Rectangle()
                            .fill(Color(cgColor: palette.sequentialFills[step]))
                            .frame(width: 11, height: 9)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 2))
                Text(mode == .depth ? "deep" : "old").foregroundStyle(.secondary)
            }

            if showsCapacity {
                Divider().frame(height: 11)
                swatch(Color(cgColor: palette.freeSpaceFill), "Free", hatched: true)
            }
        }
    }

    private func swatch(_ color: Color, _ label: String, hatched: Bool = false) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: 9, height: 9)
                .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(.primary.opacity(0.18)))
            Text(label).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Simple states

private struct ScanProgressView: View {
    var progress: ScanProgress
    var onCancel: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text("\(Formatting.count(progress.filesScanned)) files · "
                 + "\(Formatting.count(progress.directoriesScanned)) folders · "
                 + Formatting.bytes(progress.bytesScanned))
                .font(.headline).monospacedDigit()
            Text(progress.currentPath)
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 460)
            Button("Cancel", role: .cancel, action: onCancel)
                .keyboardShortcut(.cancelAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MessageView: View {
    var symbol: String
    var title: String
    var detail: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .thin)).foregroundStyle(.secondary)
            Text(title).font(.title3)
            Text(detail)
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension ScanModel.State {
    var finishedResult: ScanResult? {
        if case .finished(let result) = self { return result }
        return nil
    }
}
