import Foundation

struct VolumeInfo: Identifiable, Hashable {
    var id: String { url.path }

    var url: URL
    var name: String
    /// Total bytes the volume can hold. Zero when the filesystem does not report it.
    var totalCapacity: UInt64
    /// Bytes free, matching what `df` calls available.
    var availableCapacity: UInt64
    var isRemovable: Bool
    var isInternal: Bool
    var isReadOnly: Bool

    var usedCapacity: UInt64 { totalCapacity > availableCapacity ? totalCapacity - availableCapacity : 0 }

    var usedFraction: Double {
        totalCapacity > 0 ? Double(usedCapacity) / Double(totalCapacity) : 0
    }
}

enum VolumeInventory {

    /// Volumes worth offering to scan: the ones Finder shows in the sidebar.
    ///
    /// `skipHiddenVolumes` filters out the machinery — `/System/Volumes/VM`,
    /// `Preboot`, `Update`, `xarts` and friends. Those are real mounts and the
    /// scanner will still stop at them, but nobody opens a disk map to look at
    /// `iSCPreboot`.
    static func mounted() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsReadOnlyKey,
            .volumeIsBrowsableKey, .volumeIsRootFileSystemKey,
        ]

        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []

        var found: [VolumeInfo] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            guard values.volumeIsBrowsable ?? true else { continue }

            let isRoot = values.volumeIsRootFileSystem ?? (url.path == "/")
            found.append(VolumeInfo(
                url: url,
                name: values.volumeName ?? (isRoot ? "Macintosh HD" : url.lastPathComponent),
                totalCapacity: UInt64(values.volumeTotalCapacity ?? 0),
                availableCapacity: UInt64(values.volumeAvailableCapacity ?? 0),
                isRemovable: values.volumeIsRemovable ?? false,
                isInternal: values.volumeIsInternal ?? false,
                isReadOnly: values.volumeIsReadOnly ?? false))
        }

        // Boot volume first, then internal, then the rest — Finder's order.
        return found.sorted { lhs, rhs in
            if (lhs.url.path == "/") != (rhs.url.path == "/") { return lhs.url.path == "/" }
            if lhs.isInternal != rhs.isInternal { return lhs.isInternal }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// Capacity for the volume containing `path`, and whether that path *is* the
    /// volume's root. Free space is only meaningful to draw in the second case:
    /// showing "402 GB free" beside a scan of `~/Documents` would invite the
    /// reading that the folder is mostly empty.
    static func capacity(forScanRoot path: String) -> (info: VolumeInfo, isVolumeRoot: Bool)? {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsReadOnlyKey,
            .volumeURLKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, total > 0 else { return nil }

        let volumeURL = values.volume ?? url
        let info = VolumeInfo(
            url: volumeURL,
            name: values.volumeName ?? volumeURL.lastPathComponent,
            totalCapacity: UInt64(total),
            availableCapacity: UInt64(values.volumeAvailableCapacity ?? 0),
            isRemovable: values.volumeIsRemovable ?? false,
            isInternal: values.volumeIsInternal ?? false,
            isReadOnly: values.volumeIsReadOnly ?? false)

        let isRoot = volumeURL.standardizedFileURL.path == url.standardizedFileURL.path
        return (info, isRoot)
    }
}
