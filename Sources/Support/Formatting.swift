import Foundation

enum Formatting {
    /// Decimal units, matching how Finder and the volume capacity APIs report size.
    static func bytes(_ value: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: Int64(clamping: value))
    }

    static func count(_ value: Int) -> String {
        value.formatted(.number.grouping(.automatic))
    }

    static func duration(_ value: TimeInterval) -> String {
        value < 1 ? String(format: "%.0f ms", value * 1000) : String(format: "%.2f s", value)
    }
}

extension FileNode {
    /// Rebuilds the absolute path for a node reached by following `route` from a
    /// tree rooted at `rootPath`. Paths are not stored per node — see `FileNode`.
    static func path(rootPath: String, route: [String]) -> String {
        route.reduce(into: rootPath) { partial, component in
            partial = partial.hasSuffix("/") ? partial + component : partial + "/" + component
        }
    }
}
