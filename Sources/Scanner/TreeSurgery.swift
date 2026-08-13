import Foundation

/// Structural edits applied to an assembled tree.
///
/// Only the `/` two-pass scan needs these today: the first pass stops at the
/// `/System/Volumes/Data` mount point and leaves a zero-byte placeholder, and
/// the second pass produces the subtree that belongs there.
enum TreeSurgery {

    /// Replaces the node reached by `components` with `node`, correcting every
    /// ancestor's size and file count on the way back up. Returns the tree with
    /// `node` appended at the root if the path does not exist, so bytes are
    /// never silently dropped.
    static func graft(_ node: FileNode, at components: [String], into tree: FileNode) -> FileNode {
        func replace(_ current: FileNode, _ remaining: ArraySlice<String>) -> FileNode? {
            guard let head = remaining.first,
                  let position = current.children.firstIndex(where: { $0.name == head })
            else { return nil }

            let existing = current.children[position]
            let replacement: FileNode
            if remaining.count == 1 {
                replacement = node
            } else if let deeper = replace(existing, remaining.dropFirst()) {
                replacement = deeper
            } else {
                return nil
            }

            var updated = current
            updated.children[position] = replacement
            updated.size = updated.size &- existing.size &+ replacement.size
            updated.fileCount = updated.fileCount - existing.fileCount + replacement.fileCount
            updated.children.sort { $0.size > $1.size }
            return updated
        }

        if let grafted = replace(tree, components[...]) { return grafted }

        var fallback = tree
        fallback.children.append(node)
        fallback.size &+= node.size
        fallback.fileCount += node.fileCount
        fallback.children.sort { $0.size > $1.size }
        return fallback
    }

    /// Drops subtrees that hold no files, and subtracts what it drops so the
    /// tree stays internally consistent.
    ///
    /// This exists because of how firmlinks report identity. Measured on macOS 26:
    /// read as an entry of `/`, the directory `Users` reports a *synthetic* inode
    /// (`1152921500312571350`) drawn from the System volume's namespace; read as
    /// an entry of `/System/Volumes/Data` the same directory reports its real
    /// Data-volume inode (`20292`). One level deeper the two views agree exactly
    /// — `cb`, `admin` and `Shared` report identical inodes either way.
    ///
    /// So the inode claim in the residue pass deduplicates everything *inside* a
    /// firmlinked directory, but cannot recognise the firmlinked directory
    /// itself. What survives is a shell: `Users` with no children and a few
    /// hundred bytes of its own directory metadata. Those shells are what this
    /// prunes. The bytes involved are negligible; the point is that a treemap
    /// showing an empty second "Users" would read as a bug.
    static func pruningEmptySubtrees(_ node: FileNode) -> FileNode? {
        guard node.isDirectoryLike else { return node }

        var kept: [FileNode] = []
        var removedBytes: UInt64 = 0
        for child in node.children {
            if let pruned = pruningEmptySubtrees(child) {
                kept.append(pruned)
                removedBytes &+= child.size - pruned.size
            } else {
                removedBytes &+= child.size
            }
        }

        // Keyed on file count, not size: a firmlink shell still reports its own
        // directory metadata, so a size test would keep every one of them.
        if kept.isEmpty && node.fileCount == 0 { return nil }

        var result = node
        result.children = kept
        result.size &-= min(removedBytes, result.size)
        return result
    }
}
