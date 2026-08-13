import Darwin
import Foundation

/// Concurrent directory scanner.
///
/// ## Why threads and not a `TaskGroup`
///
/// `getattrlistbulk` is a blocking syscall. Swift concurrency's cooperative pool
/// is sized to the core count and assumes tasks yield rather than block; parking
/// every one of its threads inside a syscall starves the pool, and the progress
/// stream is one of the things that starves. So the workers below are ordinary
/// GCD blocks on a concurrent queue, bounded to `options.workerCount`, bridged
/// back to `async` once at the top. The bound the brief asked for is still there,
/// it just lives in a work queue instead of a task group.
///
/// ## Why a flat record table and not recursion
///
/// Workers pull directories off a shared LIFO stack and write their results into
/// a flat array; the tree is assembled afterwards in one linear pass. Because a
/// child directory can only be pushed by its parent, a child's index is always
/// greater than its parent's, so iterating the array *backwards* builds every
/// node after its children exist — no recursion, no locks during assembly. The
/// stack is LIFO rather than FIFO to keep traversal depth-first-ish, which keeps
/// the pending set small and the page cache warm.
///
/// ## What this does *not* do: APFS clones
///
/// The brief asked to deduplicate hardlinks and APFS clones by `(deviceID, inode)`.
/// That works for hardlinks — they share an inode by definition — but a clone
/// (`cp -c`, Finder duplicate, many installers) is a *distinct* inode whose
/// blocks are shared copy-on-write. Verified on this machine: a cloned file
/// reports its own inode, `nlink == 1`, and the full allocated size. No
/// `(dev, inode)` scheme can catch it, and `du` double-counts clones for the same
/// reason. The honest fix is `ATTR_CMNEXT_PRIVATESIZE`, which reports bytes
/// unique to a file, but it requires `VOL_CAP_FMT_CLONE_MAPPING` and this
/// volume reports that capability as unsupported. So: hardlinks are deduplicated
/// and reported; clones are counted once per copy, and the total can exceed real
/// disk usage on a volume with many clones.
enum DirectoryScanner {

    static func events(
        root: URL,
        options: ScanOptions = ScanOptions()
    ) -> AsyncThrowingStream<ScanEvent, Error> {
        AsyncThrowingStream { continuation in
            let engine = ScanEngine(root: root, options: options)
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let result = try await engine.run { progress in
                        continuation.yield(.progress(progress))
                    }
                    continuation.yield(.finished(result))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                engine.cancel()
                task.cancel()
            }
        }
    }

    /// Convenience wrapper for callers that only want the result.
    static func scan(
        root: URL,
        options: ScanOptions = ScanOptions(),
        onProgress: @escaping @Sendable (ScanProgress) -> Void = { _ in }
    ) async throws -> ScanResult {
        for try await event in events(root: root, options: options) {
            switch event {
            case .progress(let progress): onProgress(progress)
            case .finished(let result): return result
            }
        }
        throw CancellationError()
    }
}

// MARK: - Engine

private struct PendingDirectory {
    var index: Int
    var path: String
}

private struct PendingChild {
    var name: String
    var path: String
    var kind: FileNode.Kind
    var flags: FileNode.Flags
    var modifiedEpoch: Int32
    var ownBytes: UInt64
}

private struct DirectoryRecord {
    var parent: Int = -1
    var name: String = ""
    var kind: FileNode.Kind = .directory
    var flags: FileNode.Flags = []
    var modifiedEpoch: Int32 = FileNode.unknownDate
    var ownBytes: UInt64 = 0
    var leaves: [FileNode] = []
    var childDirectories: [Int] = []
    var leafBytes: UInt64 = 0
    var leafFileCount: Int32 = 0
}

private struct InodeKey: Hashable {
    var device: Int32
    var inode: UInt64
}

/// All shared mutable state lives here, guarded by explicit locks. `@unchecked
/// Sendable` is load-bearing: every stored property below is only ever touched
/// while holding the lock named in its comment.
private final class ScanEngine: @unchecked Sendable {

    private let rootURL: URL
    private let options: ScanOptions
    private let classifier = BundleClassifier()

    /// Guards the work stack, the record table and the counters.
    private let queueLock = NSCondition()
    private var stack: [PendingDirectory] = []
    private var records: [DirectoryRecord] = []
    private var activeWorkers = 0
    private var cancelled = false

    private var filesScanned = 0
    private var directoriesScanned = 0
    private var bytesScanned: UInt64 = 0
    private var currentPath = ""

    /// Guards `claimedInodes` and the duplicate tallies. Separate from
    /// `queueLock` because it is hit far more often — once per multiply-linked
    /// file — and would otherwise serialise the work stack.
    private let inodeLock = NSLock()
    private var claimedInodes: Set<InodeKey> = []
    private var duplicateCount = 0
    private var duplicateBytes: UInt64 = 0
    /// Directory inodes are only tracked for the `/` two-pass scan; on an
    /// ordinary scan the insert is pure overhead.
    private var tracksDirectoryInodes = false

    /// Guards the diagnostic path lists.
    private let diagnosticsLock = NSLock()
    private var unreadableCount = 0
    private var unreadablePaths: [String] = []
    private var skippedMountPoints: [String] = []

    private var rootDeviceID: Int32 = 0

    /// Data-volume-relative paths that a firmlink already exposes under `/`.
    /// Written once before any worker starts and only read thereafter.
    private var firmlinkTargets: Set<String> = []


    private let workQueue = DispatchQueue(
        label: "com.dialogs.DiskUsage.scan", qos: .userInitiated, attributes: .concurrent)

    init(root: URL, options: ScanOptions) {
        self.rootURL = root
        self.options = options
    }

    func cancel() {
        queueLock.lock()
        cancelled = true
        queueLock.broadcast()
        queueLock.unlock()
    }

    // MARK: Top level

    func run(onProgress: @escaping @Sendable (ScanProgress) -> Void) async throws -> ScanResult {
        let started = Date()
        let rootPath = rootURL.standardizedFileURL.path

        var rootStat = stat()
        if lstat(rootPath, &rootStat) == 0 {
            rootDeviceID = Int32(rootStat.st_dev)
        }

        let scanningSystemRoot = (rootPath == "/")
        tracksDirectoryInodes = scanningSystemRoot && options.includeDataVolumeResidue
        if tracksDirectoryInodes {
            firmlinkTargets = Firmlinks.targets()
        }

        let interval = UInt64(options.progressInterval * 1_000_000_000)
        let ticker = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard let engine = self, !Task.isCancelled else { return }
                onProgress(engine.progressSnapshot())
            }
        }
        defer { ticker.cancel() }

        var rootNode = try await withTaskCancellationHandler {
            try await runPass(rootPath: rootPath, rootName: displayName(for: rootPath, url: rootURL))
        } onCancel: {
            cancel()
        }

        // Second pass: content on the Data volume that no firmlink exposes.
        if scanningSystemRoot, options.includeDataVolumeResidue, !isCancelled {
            if var residue = try? await runPass(
                rootPath: Firmlinks.dataVolumeRoot,
                rootName: "Data",
                markResidue: true
            ) {
                residue = TreeSurgery.pruningEmptySubtrees(residue) ?? residue
                if residue.size > 0 {
                    rootNode = TreeSurgery.graft(
                        residue, at: ["System", "Volumes", "Data"], into: rootNode)
                }
            }
        }

        try Task.checkCancellation()
        if isCancelled { throw CancellationError() }

        return makeResult(root: rootNode, rootPath: rootPath, started: started)
    }

    /// Synchronous because `NSLock` may not be acquired from an async context.
    private func makeResult(root: FileNode, rootPath: String, started: Date) -> ScanResult {
        queueLock.lock()
        let files = filesScanned
        let directories = directoriesScanned
        queueLock.unlock()

        inodeLock.lock()
        let dupCount = duplicateCount
        let dupBytes = duplicateBytes
        inodeLock.unlock()

        diagnosticsLock.lock()
        let unreadableTotal = unreadableCount
        let unreadableList = unreadablePaths
        let mountList = skippedMountPoints
        diagnosticsLock.unlock()

        return ScanResult(
            root: root,
            rootPath: rootPath,
            elapsed: Date().timeIntervalSince(started),
            fileCount: files,
            directoryCount: directories,
            hardlinkDuplicatesSkipped: dupCount,
            hardlinkBytesSkipped: dupBytes,
            unreadableCount: unreadableTotal,
            unreadablePaths: unreadableList,
            skippedMountPoints: mountList)
    }

    private var isCancelled: Bool {
        queueLock.lock()
        defer { queueLock.unlock() }
        return cancelled
    }

    private func progressSnapshot() -> ScanProgress {
        queueLock.lock()
        defer { queueLock.unlock() }
        return ScanProgress(
            filesScanned: filesScanned,
            bytesScanned: bytesScanned,
            directoriesScanned: directoriesScanned,
            currentPath: currentPath)
    }

    // MARK: One traversal pass

    private func runPass(
        rootPath: String,
        rootName: String,
        markResidue: Bool = false
    ) async throws -> FileNode {
        seedWorkStack(rootPath: rootPath, rootName: rootName, markResidue: markResidue)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            for _ in 0..<max(1, options.workerCount) {
                workQueue.async(group: group) { [self] in workerLoop(markResidue: markResidue) }
            }
            group.notify(queue: workQueue) { continuation.resume() }
        }

        return assembleTree(markResidue: markResidue)
    }

    private func seedWorkStack(rootPath: String, rootName: String, markResidue: Bool) {
        queueLock.lock()
        defer { queueLock.unlock() }
        stack.removeAll(keepingCapacity: true)
        records.removeAll(keepingCapacity: true)

        var rootRecord = DirectoryRecord()
        rootRecord.name = rootName
        rootRecord.parent = -1
        if markResidue { rootRecord.flags.insert(.dataResidue) }
        var rootStat = stat()
        if lstat(rootPath, &rootStat) == 0 {
            rootRecord.modifiedEpoch = Int32(
                clamping: Int64(rootStat.st_mtimespec.tv_sec) - 978_307_200)
        }
        records.append(rootRecord)
        stack.append(PendingDirectory(index: 0, path: rootPath))
    }

    /// Pops directories until the stack is empty *and* no worker is still
    /// producing. `NSCondition` rather than a poll loop: an idle worker sleeps
    /// instead of burning a core the busy workers want.
    private func nextDirectory() -> PendingDirectory? {
        queueLock.lock()
        defer { queueLock.unlock() }
        while true {
            if cancelled { queueLock.broadcast(); return nil }
            if let job = stack.popLast() {
                activeWorkers += 1
                return job
            }
            if activeWorkers == 0 {
                queueLock.broadcast()
                return nil
            }
            queueLock.wait()
        }
    }

    private func workerLoop(markResidue: Bool) {
        let reader = BulkDirectoryReader()
        var entries: [DirectoryEntry] = []
        entries.reserveCapacity(512)

        while let job = nextDirectory() {
            var record = DirectoryRecord()
            var children: [PendingChild] = []

            do {
                try reader.read(directory: job.path, into: &entries)
            } catch {
                record.flags.insert(.unreadable)
                noteUnreadable(job.path)
            }

            for entry in entries {
                let childPath = Self.join(job.path, entry.name)

                switch entry.type {
                case .directory:
                    // The inode claim below cannot see these: a firmlink root
                    // reports a synthetic inode when read through `/` and its
                    // real one when read through the Data volume, so the two
                    // views never match. The published firmlink table is the
                    // only reliable way to recognise them.
                    if markResidue, let relative = Firmlinks.dataRelativePath(of: childPath),
                       firmlinkTargets.contains(relative) {
                        continue
                    }

                    let crossesVolume = entry.isMountPoint
                        || (rootDeviceID != 0 && entry.deviceID != 0 && entry.deviceID != rootDeviceID)

                    if crossesVolume && !options.crossVolumeBoundaries {
                        noteSkippedMount(childPath)
                        record.leaves.append(FileNode(
                            name: entry.name,
                            size: 0,
                            kind: .directory,
                            flags: [.mountPoint],
                            modifiedEpoch: entry.modifiedEpoch))
                        continue
                    }

                    // Firmlinks are not mount points and share the volume-group
                    // device id, so they traverse normally. The inode claim below
                    // is what stops the second pass re-counting them.
                    if tracksDirectoryInodes {
                        guard claimInode(device: entry.deviceID, inode: entry.fileID) else {
                            continue
                        }
                    }

                    var flags: FileNode.Flags = markResidue ? [.dataResidue] : []
                    if entry.isMountPoint { flags.insert(.mountPoint) }
                    children.append(PendingChild(
                        name: entry.name,
                        path: childPath,
                        kind: classifier.isBundle(directoryNamed: entry.name) ? .bundle : .directory,
                        flags: flags,
                        modifiedEpoch: entry.modifiedEpoch,
                        ownBytes: entry.allocatedSize))

                case .regular, .symlink, .none, .block, .character, .socket, .fifo, .bad:
                    var flags: FileNode.Flags = markResidue ? [.dataResidue] : []

                    // Only multiply-linked files can be duplicates, so the common
                    // case never touches the shared set.
                    if entry.linkCount > 1 {
                        guard claimInode(
                            device: entry.deviceID,
                            inode: entry.fileID,
                            tallyingDuplicateBytes: entry.allocatedSize
                        ) else { continue }
                        flags.insert(.hardlinked)
                    }

                    let kind: FileNode.Kind
                    switch entry.type {
                    case .regular: kind = .file
                    case .symlink: kind = .symlink
                    default: kind = .other
                    }

                    record.leaves.append(FileNode(
                        name: entry.name,
                        size: entry.allocatedSize,
                        kind: kind,
                        flags: flags,
                        modifiedEpoch: entry.modifiedEpoch,
                        fileCount: 1))
                    record.leafBytes &+= entry.allocatedSize
                    record.leafFileCount &+= 1
                }
            }

            complete(job: job, record: record, children: children)
        }
    }

    private func complete(job: PendingDirectory, record: DirectoryRecord, children: [PendingChild]) {
        queueLock.lock()

        var stored = record
        stored.parent = records[job.index].parent
        stored.name = records[job.index].name
        stored.kind = records[job.index].kind
        stored.flags.formUnion(records[job.index].flags)
        stored.modifiedEpoch = records[job.index].modifiedEpoch
        stored.ownBytes = records[job.index].ownBytes

        for child in children {
            let index = records.count
            var childRecord = DirectoryRecord()
            childRecord.parent = job.index
            childRecord.name = child.name
            childRecord.kind = child.kind
            childRecord.flags = child.flags
            childRecord.modifiedEpoch = child.modifiedEpoch
            childRecord.ownBytes = child.ownBytes
            records.append(childRecord)
            stored.childDirectories.append(index)
            stack.append(PendingDirectory(index: index, path: child.path))
        }

        records[job.index] = stored

        filesScanned += Int(record.leafFileCount)
        bytesScanned &+= record.leafBytes
        directoriesScanned += 1
        currentPath = job.path

        activeWorkers -= 1
        queueLock.broadcast()
        queueLock.unlock()
    }

    /// Returns true when this `(device, inode)` had not been seen before.
    ///
    /// `tallyingDuplicateBytes` must be non-nil for files and nil for the
    /// directory claims made during the `/` residue pass — those are structural
    /// deduplication, not storage the user reclaims by deleting anything. Note
    /// that it is a `UInt64?` and not a `bytes > 0` test: a decmpfs-compressed
    /// file reports zero allocated bytes because its data lives in an extended
    /// attribute, and those duplicates still need counting. On `/usr/share`
    /// alone that distinction is worth 308 of 2640 hardlink duplicates.
    private func claimInode(
        device: Int32,
        inode: UInt64,
        tallyingDuplicateBytes bytes: UInt64? = nil
    ) -> Bool {
        let key = InodeKey(device: device, inode: inode)
        inodeLock.lock()
        defer { inodeLock.unlock() }
        if claimedInodes.insert(key).inserted { return true }
        if let bytes {
            duplicateCount += 1
            duplicateBytes &+= bytes
        }
        return false
    }

    private func noteUnreadable(_ path: String) {
        diagnosticsLock.lock()
        unreadableCount += 1
        if unreadablePaths.count < options.maxRecordedUnreadablePaths {
            unreadablePaths.append(path)
        }
        diagnosticsLock.unlock()
    }

    private func noteSkippedMount(_ path: String) {
        diagnosticsLock.lock()
        if skippedMountPoints.count < 128 { skippedMountPoints.append(path) }
        diagnosticsLock.unlock()
    }

    // MARK: Assembly

    /// Backwards linear pass: every child index exceeds its parent's, so by the
    /// time we reach index `i` all of its children are already built.
    private func assembleTree(markResidue: Bool) -> FileNode {
        queueLock.lock()
        var table = records
        queueLock.unlock()

        guard !table.isEmpty else {
            return FileNode(name: "", size: 0, kind: .directory)
        }

        var built = [FileNode?](repeating: nil, count: table.count)

        for index in stride(from: table.count - 1, through: 0, by: -1) {
            var children = table[index].leaves
            var total = table[index].leafBytes &+ table[index].ownBytes
            var files = table[index].leafFileCount

            for childIndex in table[index].childDirectories {
                guard let child = built[childIndex] else { continue }
                children.append(child)
                total &+= child.size
                files &+= child.fileCount
                // Release the intermediate reference now that it is owned by the parent.
                built[childIndex] = nil
            }

            // Descending order is what the squarified layout expects in Milestone 2.
            children.sort { $0.size > $1.size }

            let kind = table[index].kind
            if kind == .bundle && options.dropBundleContents {
                children = []
            }

            built[index] = FileNode(
                name: table[index].name,
                size: total,
                kind: kind,
                flags: table[index].flags,
                modifiedEpoch: table[index].modifiedEpoch,
                fileCount: files,
                children: children)

            table[index].leaves = []
        }

        return built[0] ?? FileNode(name: "", size: 0, kind: .directory)
    }

    // MARK: Helpers

    @inline(__always)
    private static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    private func displayName(for path: String, url: URL) -> String {
        if path == "/" { return "/" }
        return url.lastPathComponent.isEmpty ? path : url.lastPathComponent
    }
}
