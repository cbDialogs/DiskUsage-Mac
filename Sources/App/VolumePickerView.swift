import SwiftUI

/// Launch screen: which volume, or an arbitrary folder.
struct VolumePickerView: View {
    var volumes: [VolumeInfo]
    var onScan: (URL) -> Void
    var onChooseFolder: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("What's using your disk?")
                    .font(.largeTitle.weight(.medium))
                    .padding(.top, 8)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14)], spacing: 14) {
                    ForEach(volumes) { volume in
                        VolumeCard(volume: volume) { onScan(volume.url) }
                    }
                    ChooseFolderCard(action: onChooseFolder)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct VolumeCard: View {
    var volume: VolumeInfo
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .font(.title2)
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(volume.name)
                            .font(.headline)
                            .lineLimit(1)
                        Text(volume.url.path)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                }

                CapacityBar(fraction: volume.usedFraction)

                HStack {
                    Text("\(Formatting.bytes(volume.usedCapacity)) used")
                    Spacer()
                    Text("\(Formatting.bytes(volume.availableCapacity)) free")
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .monospacedDigit()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(volume.name), \(Formatting.bytes(volume.availableCapacity)) free "
                            + "of \(Formatting.bytes(volume.totalCapacity))")
    }

    private var symbol: String {
        if volume.isRemovable { return "externaldrive" }
        return volume.url.path == "/" ? "internaldrive.fill" : "internaldrive"
    }
}

private struct CapacityBar: View {
    var fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(fraction > 0.9 ? AnyShapeStyle(.red) : AnyShapeStyle(.tint))
                    .frame(width: max(2, geometry.size.width * min(max(fraction, 0), 1)))
            }
        }
        .frame(height: 6)
    }
}

private struct ChooseFolderCard: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: "folder.badge.plus").font(.title2)
                Text("Choose Folder…").font(.headline)
                Text("Scan any directory").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.quaternary, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        }
        .buttonStyle(.plain)
    }
}
