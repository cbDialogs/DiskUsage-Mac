import Foundation

/// One entry in the scanned tree.
///
/// This is a value type on purpose. The tree is built strictly bottom-up (a
/// directory's children are complete before the directory itself exists), so
/// there is never a deep in-place mutation and never a structural copy — which
/// is what would otherwise make a recursive struct expensive. In exchange we
/// get a `Sendable` tree that crosses concurrency domains for free, and
/// contiguous sibling storage, which the layout pass in Milestone 2 walks a lot.
///
/// Note what is deliberately *absent*: the full path. Storing it per node costs
/// roughly 80 bytes × node count (well over 100 MB on a full volume) to hold
/// data that is trivially reconstructed while descending. `path(to:)` in
/// `FileNode+Path.swift` rebuilds it on demand.
struct FileNode: Sendable {

    enum Kind: UInt8, Sendable {
        case file
        case directory
        /// A directory the user thinks of as a single object (`.app`, `.photoslibrary`).
        /// Children are still retained — see `ScanOptions.dropBundleContents`.
        case bundle
        /// Counted at its own allocated size, never followed.
        case symlink
        /// Sockets, FIFOs, device nodes.
        case other
    }

    struct Flags: OptionSet, Sendable, Hashable {
        let rawValue: UInt8
        init(rawValue: UInt8) { self.rawValue = rawValue }

        /// Directory that could not be opened or read (usually needs Full Disk Access).
        static let unreadable  = Flags(rawValue: 1 << 0)
        /// A mount point we stopped at rather than crossing into.
        static let mountPoint  = Flags(rawValue: 1 << 1)
        /// This file has link count > 1 and is the occurrence we chose to bill.
        static let hardlinked  = Flags(rawValue: 1 << 2)
        /// Content reachable only via `/System/Volumes/Data`, grafted in by the
        /// second pass. See `DirectoryScanner`.
        static let dataResidue = Flags(rawValue: 1 << 3)
        /// Synthetic node standing for unused capacity on the volume.
        static let freeSpace   = Flags(rawValue: 1 << 4)
        /// Synthetic node standing for space the volume reports as used that
        /// the scan could not attribute to any file.
        static let unaccounted = Flags(rawValue: 1 << 5)
    }

    /// Last path component only.
    var name: String
    /// Allocated bytes on disk for this node and everything beneath it.
    var size: UInt64
    var kind: Kind
    var flags: Flags
    /// Seconds since the 2001 reference date, or `Self.unknownDate`.
    /// Int32 rather than `Date?` saves 12 bytes/node and still covers 1933–2069.
    var modifiedEpoch: Int32
    /// Number of non-directory entries in this subtree.
    var fileCount: Int32
    /// Sorted by `size` descending — the squarified layout in Milestone 2
    /// requires descending input, so we pay for the sort once, here.
    var children: [FileNode]

    static let unknownDate = Int32.min

    var isDirectoryLike: Bool { kind == .directory || kind == .bundle }

    var modified: Date? {
        modifiedEpoch == Self.unknownDate
            ? nil
            : Date(timeIntervalSinceReferenceDate: TimeInterval(modifiedEpoch))
    }

    init(
        name: String,
        size: UInt64,
        kind: Kind,
        flags: Flags = [],
        modifiedEpoch: Int32 = FileNode.unknownDate,
        fileCount: Int32 = 0,
        children: [FileNode] = []
    ) {
        self.name = name
        self.size = size
        self.kind = kind
        self.flags = flags
        self.modifiedEpoch = modifiedEpoch
        self.fileCount = fileCount
        self.children = children
    }
}

extension FileNode {
    /// Total nodes in this subtree. O(n) — for diagnostics, not for hot paths.
    var nodeCount: Int {
        1 + children.reduce(0) { $0 + $1.nodeCount }
    }

    /// Depth-first walk, parents before children.
    func forEachNode(_ body: (FileNode) throws -> Void) rethrows {
        try body(self)
        for child in children { try child.forEachNode(body) }
    }
}

extension FileNode {
    /// Follows a route of names from this node. Used for drill-down, which
    /// stores a route rather than a node so it survives a rescan.
    func node(at route: [String]) -> FileNode? {
        var current = self
        for name in route {
            guard let next = current.children.first(where: { $0.name == name }) else { return nil }
            current = next
        }
        return current
    }
}
