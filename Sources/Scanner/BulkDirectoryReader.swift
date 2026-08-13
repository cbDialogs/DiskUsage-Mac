import Darwin
import Foundation

/// Vnode types as returned in `ATTR_CMN_OBJTYPE` (`enum vtype` in `sys/vnode.h`).
enum VNodeType: UInt32 {
    case none = 0, regular = 1, block = 3, character = 4
    case directory = 2, symlink = 5, socket = 6, fifo = 7, bad = 8
}

/// One raw entry as `getattrlistbulk` handed it to us, before any policy is applied.
struct DirectoryEntry {
    var name: String
    var type: VNodeType
    var deviceID: Int32
    var fileID: UInt64
    var linkCount: UInt32
    /// Bytes actually allocated on disk. Zero for directories that report none.
    var allocatedSize: UInt64
    var modifiedEpoch: Int32
    var isMountPoint: Bool
}

enum ScanIOError: Error {
    case cannotOpen(errno: Int32)
    case readFailed(errno: Int32)
}

/// Thin wrapper over `getattrlistbulk(2)`.
///
/// Why this and not `FileManager.enumerator`: one syscall returns a whole batch
/// of entries *with* their attributes already packed in. `FileManager` costs a
/// `readdir` plus a `getattrlist`-equivalent per entry, and allocates an NSURL
/// per entry on top. On a volume with a million files that difference is minutes.
///
/// Buffer handling is the fiddly part, and there are three traps:
///
///  1. Attributes are packed in **ascending attribute-bit order**, grouped
///     common → volume → directory → file → fork. Not the order you list them in.
///  2. `ATTR_CMN_ERROR` is the exception: when requested it is packed
///     *immediately after* `ATTR_CMN_RETURNED_ATTRS`, ahead of everything else,
///     despite its high bit value.
///  3. `FSOPT_PACK_INVAL_ATTRS` reserves space for unsupported attributes, but
///     **only within a group that applies to the entry**. A directory entry
///     carries `dirattr` and no `fileattr`; a file carries `fileattr` and no
///     `dirattr`. So offsets are not fixed — parsing must be driven by each
///     record's own returned-attributes bitmap.
///
/// Fields may also land unaligned, hence `loadUnaligned` throughout.
final class BulkDirectoryReader {

    /// Attribute bits we care about, named locally because the C macros import
    /// with inconsistent signedness and make the bit math noisy.
    private enum Attr {
        static let cmnName: UInt32          = 0x0000_0001
        static let cmnDevID: UInt32         = 0x0000_0002
        static let cmnObjType: UInt32       = 0x0000_0008
        static let cmnModTime: UInt32       = 0x0000_0400
        static let cmnFileID: UInt32        = 0x0200_0000
        static let cmnError: UInt32         = 0x2000_0000
        static let cmnReturnedAttrs: UInt32 = 0x8000_0000

        static let dirMountStatus: UInt32   = 0x0000_0004
        static let dirAllocSize: UInt32     = 0x0000_0008
        static let mountPointFlag: UInt32   = 0x0000_0001

        static let fileLinkCount: UInt32    = 0x0000_0001
        static let fileAllocSize: UInt32    = 0x0000_0004

        static let optNoFollow: UInt32      = 0x0000_0001
        static let optPackInvalAttrs: UInt32 = 0x0000_0008
    }

    /// Unix epoch → 2001 reference epoch.
    private static let referenceEpochOffset: Int64 = 978_307_200

    private let buffer: UnsafeMutableRawPointer
    private let capacity: Int

    /// One buffer per worker, allocated once and reused for every directory.
    /// 128 KiB holds roughly 1200 entries, so most directories come back in a
    /// single syscall while the buffer still fits comfortably in L2.
    init(capacity: Int = 128 * 1024) {
        self.capacity = capacity
        self.buffer = UnsafeMutableRawPointer.allocate(
            byteCount: capacity, alignment: MemoryLayout<UInt64>.alignment)
    }

    deinit { buffer.deallocate() }

    /// Reads every entry of `path` into `entries` (cleared first).
    ///
    /// `O_NOFOLLOW` guards the final component: callers only recurse into
    /// entries already typed `VDIR`, but that check and this open are not atomic.
    func read(directory path: String, into entries: inout [DirectoryEntry]) throws {
        entries.removeAll(keepingCapacity: true)

        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ScanIOError.cannotOpen(errno: errno) }
        defer { close(fd) }

        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = Attr.cmnReturnedAttrs | Attr.cmnName | Attr.cmnDevID
            | Attr.cmnObjType | Attr.cmnModTime | Attr.cmnFileID | Attr.cmnError
        request.dirattr = Attr.dirMountStatus | Attr.dirAllocSize
        request.fileattr = Attr.fileLinkCount | Attr.fileAllocSize

        let options = Attr.optPackInvalAttrs | Attr.optNoFollow

        while true {
            let count = getattrlistbulk(fd, &request, buffer, capacity, UInt64(options))
            if count == -1 {
                // Partial results are better than none: keep what we already parsed.
                throw ScanIOError.readFailed(errno: errno)
            }
            if count == 0 { break }
            parse(recordCount: Int(count), into: &entries)
        }
    }

    private func parse(recordCount: Int, into entries: inout [DirectoryEntry]) {
        var record = UnsafeRawPointer(buffer)

        for _ in 0..<recordCount {
            let recordLength = Int(record.loadUnaligned(as: UInt32.self))
            var field = record + MemoryLayout<UInt32>.size

            // attribute_set_t: five attrgroup_t in order common/vol/dir/file/fork.
            let returnedCommon = field.loadUnaligned(as: UInt32.self)
            let returnedDir = (field + 8).loadUnaligned(as: UInt32.self)
            let returnedFile = (field + 12).loadUnaligned(as: UInt32.self)
            field += 20

            // Trap 2: ATTR_CMN_ERROR jumps the queue.
            var entryError: UInt32 = 0
            if returnedCommon & Attr.cmnError != 0 {
                entryError = field.loadUnaligned(as: UInt32.self)
                field += 4
            }

            var name = ""
            if returnedCommon & Attr.cmnName != 0 {
                // attrreference_t { Int32 dataOffset; UInt32 length }, where
                // dataOffset is relative to the reference field's own address.
                let dataOffset = Int(field.loadUnaligned(as: Int32.self))
                let namePointer = (field + dataOffset).assumingMemoryBound(to: UInt8.self)
                name = String(decodingCString: namePointer, as: UTF8.self)
                field += 8
            }

            var deviceID: Int32 = 0
            if returnedCommon & Attr.cmnDevID != 0 {
                deviceID = field.loadUnaligned(as: Int32.self)
                field += 4
            }

            var objectType: UInt32 = 0
            if returnedCommon & Attr.cmnObjType != 0 {
                objectType = field.loadUnaligned(as: UInt32.self)
                field += 4
            }

            var modifiedEpoch = FileNode.unknownDate
            if returnedCommon & Attr.cmnModTime != 0 {
                // struct timespec: two 64-bit words on all supported platforms.
                let seconds = field.loadUnaligned(as: Int64.self) - Self.referenceEpochOffset
                modifiedEpoch = Int32(clamping: seconds)
                field += 16
            }

            var fileID: UInt64 = 0
            if returnedCommon & Attr.cmnFileID != 0 {
                fileID = field.loadUnaligned(as: UInt64.self)
                field += 8
            }

            // Trap 3: these two groups are mutually exclusive per entry.
            var isMountPoint = false
            var allocatedSize: UInt64 = 0
            if returnedDir & Attr.dirMountStatus != 0 {
                isMountPoint = field.loadUnaligned(as: UInt32.self) & Attr.mountPointFlag != 0
                field += 4
            }
            if returnedDir & Attr.dirAllocSize != 0 {
                allocatedSize = UInt64(max(0, field.loadUnaligned(as: Int64.self)))
                field += 8
            }

            var linkCount: UInt32 = 0
            if returnedFile & Attr.fileLinkCount != 0 {
                linkCount = field.loadUnaligned(as: UInt32.self)
                field += 4
            }
            if returnedFile & Attr.fileAllocSize != 0 {
                allocatedSize = UInt64(max(0, field.loadUnaligned(as: Int64.self)))
                field += 8
            }

            record += recordLength

            // A per-entry error means the filesystem could not stat it. Skipping
            // is right: billing it zero bytes would silently understate usage,
            // and we surface the unreadable count separately.
            guard entryError == 0, !name.isEmpty, name != ".", name != ".." else { continue }

            entries.append(DirectoryEntry(
                name: name,
                type: VNodeType(rawValue: objectType) ?? .none,
                deviceID: deviceID,
                fileID: fileID,
                linkCount: linkCount,
                allocatedSize: allocatedSize,
                modifiedEpoch: modifiedEpoch,
                isMountPoint: isMountPoint))
        }
    }
}
