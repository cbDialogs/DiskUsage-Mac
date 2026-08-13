import Foundation

struct ScanOptions: Sendable {
    /// Follow mount points into other volumes. Off by default: "how big is this
    /// disk" almost never means "and every disk attached to it".
    var crossVolumeBoundaries = false

    /// After scanning `/`, make a second pass over `/System/Volumes/Data` to pick
    /// up content that no firmlink exposes — `.Spotlight-V100`,
    /// `.DocumentRevisions-V100`, `macOS Install Data`, `MobileSoftwareUpdate`.
    /// These are routinely tens of gigabytes. Only meaningful when the root is `/`.
    var includeDataVolumeResidue = true

    /// Drop bundle children at scan time to save memory. Off by default so the
    /// "descend into bundles" preference can be toggled in the UI without
    /// rescanning; the cost is that an `.app`'s thousands of nodes stay resident.
    var dropBundleContents = false

    /// Directory I/O parallelises well on APFS, but these are blocking syscalls
    /// so the workers are real threads, not cooperative-pool tasks.
    var workerCount = ProcessInfo.processInfo.activeProcessorCount

    /// Progress emission interval. ~10/sec keeps the UI off the critical path.
    var progressInterval: TimeInterval = 0.1

    /// Cap on retained unreadable paths, so a permission-denied scan of `/`
    /// cannot accumulate an unbounded list. The *count* stays exact.
    var maxRecordedUnreadablePaths = 1000

    init() {}
}

struct ScanProgress: Sendable {
    var filesScanned: Int = 0
    var bytesScanned: UInt64 = 0
    var directoriesScanned: Int = 0
    var currentPath: String = ""
}

struct ScanResult: Sendable, Identifiable {
    /// Distinguishes one scan from the next, so caches keyed on "which tree"
    /// invalidate when the tree is replaced.
    let id = UUID()

    var root: FileNode
    var rootPath: String
    var elapsed: TimeInterval

    var totalBytes: UInt64 { root.size }
    var fileCount: Int
    var directoryCount: Int

    /// Additional occurrences of files we had already counted, and the bytes we
    /// therefore did *not* add. Hardlinks only — see the note on APFS clones in
    /// `DirectoryScanner`.
    var hardlinkDuplicatesSkipped: Int
    var hardlinkBytesSkipped: UInt64

    /// Directories we could not read. Almost always Full Disk Access.
    var unreadableCount: Int
    var unreadablePaths: [String]

    /// Mount points we stopped at because `crossVolumeBoundaries` was false.
    var skippedMountPoints: [String]
}

enum ScanEvent: Sendable {
    case progress(ScanProgress)
    case finished(ScanResult)
}
