import Foundation
import UniformTypeIdentifiers

/// Decides whether a directory should read as a single object.
///
/// Extension lookup is cached because `UTType` resolution is comparatively slow
/// and directory extensions repeat constantly (a `/Applications` scan asks about
/// `app` thousands of times).
final class BundleClassifier: @unchecked Sendable {

    /// Seeded with the cases that matter most, including ones UTType does not
    /// reliably report as packages on every system.
    private static let known: Set<String> = [
        "app", "photoslibrary", "bundle", "framework", "plugin", "kext",
        "appex", "xpc", "prefpane", "qlgenerator", "mdimporter", "component",
        "aplibrary", "musiclibrary", "tvlibrary", "imovielibrary", "theater",
        "fcpbundle", "logicx", "band", "pages", "numbers", "key", "rtfd",
        "sparsebundle", "scptd", "download"
    ]

    private let lock = NSLock()
    private var cache: [String: Bool] = [:]

    func isBundle(directoryNamed name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let ext = String(name[name.index(after: dot)...]).lowercased()
        guard !ext.isEmpty, ext.count <= 20 else { return false }

        lock.lock()
        if let cached = cache[ext] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        var result = Self.known.contains(ext)
        if !result, let type = UTType(filenameExtension: ext) {
            result = type.conforms(to: .package) || type.conforms(to: .bundle)
        }

        lock.lock()
        cache[ext] = result
        lock.unlock()
        return result
    }
}
