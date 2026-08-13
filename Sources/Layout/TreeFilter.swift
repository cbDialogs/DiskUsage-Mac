import Foundation

/// Prunes a scanned tree down to what the user asked to see.
///
/// A pure function over the tree, like the layout, so it is testable on its own
/// and its result can be cached on the criteria.
///
/// Filtering deliberately *rewrites sizes*: a directory that keeps two of its
/// two hundred children shrinks to the size of those two. That is the whole
/// point — the treemap's areas have to keep meaning "this is how much of what
/// you are looking at", or a filtered view would show a folder at full size
/// with almost nothing inside it.
enum TreeFilter {

    struct Criteria: Hashable, Sendable {
        /// Hide anything smaller than this.
        var minimumSize: UInt64 = 0
        /// Name substring, or an extension when written as `.ext` or `*.ext`.
        var text: String = ""

        var isActive: Bool { minimumSize > 0 || !trimmedText.isEmpty }

        var trimmedText: String {
            text.trimmingCharacters(in: .whitespaces)
        }

        /// `.png` and `*.png` mean "extension is png"; anything else is a
        /// substring match. Extension matching matters because a bare substring
        /// of "png" also hits `png-utils` and every path containing it.
        fileprivate var extensionQuery: String? {
            let query = trimmedText.lowercased()
            if query.hasPrefix("*.") { return String(query.dropFirst(2)) }
            if query.hasPrefix("."), query.count > 1 { return String(query.dropFirst()) }
            return nil
        }
    }

    /// Returns the filtered tree, or nil when nothing inside it survives.
    static func apply(_ criteria: Criteria, to node: FileNode) -> FileNode? {
        guard criteria.isActive else { return node }
        return filter(node, criteria: criteria, ancestorMatched: false)
    }

    private static func filter(
        _ node: FileNode, criteria: Criteria, ancestorMatched: Bool
    ) -> FileNode? {
        let hasTextQuery = !criteria.trimmedText.isEmpty
        // An *explicit* name match, as distinct from the trivial "everything
        // matches an empty query". The difference matters below: without it, a
        // size-only filter treats every directory as a match and the view fills
        // with zero-byte shells of folders whose contents were all filtered out.
        let nameMatches = hasTextQuery && matches(name: node.name, criteria: criteria)
        let passesText = ancestorMatched || !hasTextQuery || nameMatches

        guard node.isDirectoryLike, !node.children.isEmpty else {
            guard passesText, node.size >= criteria.minimumSize else { return nil }
            return node
        }

        // A directory whose own name matches keeps everything beneath it: having
        // searched for "Xcode", seeing the folder's contents is the useful
        // answer, not an empty box named Xcode.
        let subtreeMatched = ancestorMatched || nameMatches

        var kept: [FileNode] = []
        var total: UInt64 = 0
        var files: Int32 = 0
        for child in node.children {
            guard let survivor = filter(child, criteria: criteria, ancestorMatched: subtreeMatched)
            else { continue }
            kept.append(survivor)
            total &+= survivor.size
            files += survivor.fileCount
        }

        // An explicitly named directory is kept even when empty, so a search can
        // say "this exists and is empty" rather than silently dropping it.
        guard !kept.isEmpty || (nameMatches && node.size >= criteria.minimumSize) else {
            return nil
        }

        var result = node
        result.children = kept
        result.size = total
        result.fileCount = files
        return result
    }

    private static func matches(name: String, criteria: Criteria) -> Bool {
        let query = criteria.trimmedText
        guard !query.isEmpty else { return true }

        if let wanted = criteria.extensionQuery {
            guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
            return name[name.index(after: dot)...].lowercased() == wanted
        }
        return name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
