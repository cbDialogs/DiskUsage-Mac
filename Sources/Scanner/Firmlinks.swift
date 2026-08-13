import Foundation

/// The macOS firmlink table.
///
/// On a volume-group boot disk the system volume is read-only and sealed while
/// everything writable lives on a second volume mounted at
/// `/System/Volumes/Data`. Firmlinks are what stitch them into one namespace:
/// `/Users` is the Data volume's `Users`, `/usr/local` is its `usr/local`, and so
/// on. They are not symlinks and not mounts — they are invisible to
/// `ATTR_DIR_MOUNTSTATUS` and share the volume group's device id, so a traversal
/// of `/` walks straight through them without noticing.
///
/// That is convenient until you also want the Data volume's *non*-firmlinked
/// content — `.Spotlight-V100`, `.DocumentRevisions-V100`, `macOS Install Data`,
/// `MobileSoftwareUpdate` — which is reachable only as `/System/Volumes/Data/…`
/// and is routinely tens of gigabytes. Scanning both without care double-counts
/// the entire Data volume; scanning only `/` misses that content entirely.
///
/// The scanner therefore walks `/` normally and then makes a second pass over
/// `/System/Volumes/Data`, skipping every path this table names.
enum Firmlinks {

    static let dataVolumeRoot = "/System/Volumes/Data"

    /// Parses the published table. Each line is
    /// `<absolute path under />\t<relative path under the Data volume>`, e.g.
    /// `/usr/local\tusr/local`. Returns the right-hand side, which is what the
    /// residue pass compares against.
    ///
    /// Returns an empty set if the file is missing, which degrades to
    /// inode-based deduplication alone rather than to double-counting: the
    /// claim still catches everything one level below each firmlink root.
    static func targets(contentsOf path: String = "/usr/share/firmlinks") -> Set<String> {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }

        var result: Set<String> = []
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 2 else { continue }
            let target = fields[1].trimmingCharacters(in: .whitespaces)
            if !target.isEmpty { result.insert(target) }
        }
        return result
    }

    /// `/System/Volumes/Data/usr/local` -> `usr/local`.
    static func dataRelativePath(of path: String) -> String? {
        let prefix = dataVolumeRoot + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let relative = String(path.dropFirst(prefix.count))
        return relative.isEmpty ? nil : relative
    }
}
