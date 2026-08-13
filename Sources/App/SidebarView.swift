import SwiftUI

/// The twenty largest items in the current view, kept in sync with the map.
///
/// This is also the "table view" the palette's contrast check asks for: two of
/// the six fills sit below 3:1 against the surface, and the documented relief is
/// visible labelling. Every item on screen is named and sized in text here, so
/// nothing is ever identified by colour alone.
struct SidebarView: View {
    @Bindable var viewer: ViewerModel

    var body: some View {
        VStack(spacing: 0) {
            List(selection: selectionBinding) {
                Section("Largest Items") {
                    ForEach(viewer.largestItems(), id: \.name) { item in
                        SidebarRow(item: item, total: viewer.displayNode?.size ?? 0)
                            .tag(viewer.path(forChild: item.name))
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                guard item.isDirectoryLike else { return }
                                viewer.drill(toChildNamed: viewer.path(forChild: item.name))
                            }
                    }
                }
            }
            .listStyle(.sidebar)

            if let result = viewer.result {
                Divider()
                ScanSummary(result: result, viewer: viewer)
            }
        }
    }

    private var selectionBinding: Binding<String?> {
        Binding(
            get: { viewer.selection?.path },
            set: { path in
                guard let path,
                      let item = viewer.largestItems().first(where: {
                          viewer.path(forChild: $0.name) == path
                      })
                else { return viewer.selection = nil }
                viewer.selection = ViewerModel.Selection(
                    path: path, name: item.name, size: item.size)
            })
    }
}

private struct SidebarRow: View {
    var item: FileNode
    var total: UInt64

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 13)
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text(Formatting.bytes(item.size))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            ProportionBar(fraction: total > 0 ? Double(item.size) / Double(total) : 0)
        }
        .padding(.vertical, 2)
    }

    private var symbol: String {
        if item.flags.contains(.freeSpace) { return "circle.dashed" }
        if item.flags.contains(.unaccounted) { return "questionmark.circle" }
        if item.flags.contains(.mountPoint) { return "externaldrive" }
        switch item.kind {
        case .directory: return "folder"
        case .bundle: return "shippingbox"
        case .symlink: return "arrow.turn.up.right"
        default: return "doc"
        }
    }
}

private struct ProportionBar: View {
    var fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary.opacity(0.5))
                Capsule().fill(.tint.opacity(0.75))
                    .frame(width: max(1, geometry.size.width * min(max(fraction, 0), 1)))
            }
        }
        .frame(height: 3)
    }
}

private struct ScanSummary: View {
    var result: ScanResult
    var viewer: ViewerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Scanned", value: Formatting.bytes(result.totalBytes))
            LabeledContent("Files", value: Formatting.count(result.fileCount))
            if result.hardlinkDuplicatesSkipped > 0 {
                LabeledContent("Hardlinks skipped",
                               value: Formatting.count(result.hardlinkDuplicatesSkipped))
            }
            if viewer.showsCapacityContext, viewer.unaccountedBytes > 0 {
                LabeledContent("Unattributed", value: Formatting.bytes(viewer.unaccountedBytes))
            }
            if result.unreadableCount > 0 {
                LabeledContent("Unreadable folders",
                               value: Formatting.count(result.unreadableCount))
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption)
        .monospacedDigit()
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
