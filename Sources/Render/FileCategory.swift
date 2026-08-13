import Foundation
import UniformTypeIdentifiers

/// The colour classes the treemap paints by.
///
/// Exactly the set the brief names — images, video, audio, code, archives,
/// documents, other — plus `folder`, which is structural rather than a file type
/// and is painted as a recessive neutral. `other` is neutral too: it is the
/// residual slot, so it recedes rather than competing with the six real hues.
/// That leaves six categorical colours to keep separable, which is what makes
/// the palette clear its colour-vision gates in both light and dark. See
/// `TreemapPalette`.
enum FileCategory: UInt8, CaseIterable, Sendable {
    case folder = 0
    case image
    case video
    case audio
    case code
    case archive
    case document
    case other

    var label: String {
        switch self {
        case .folder: return "Folder"
        case .image: return "Images"
        case .video: return "Video"
        case .audio: return "Audio"
        case .code: return "Code"
        case .archive: return "Archives"
        case .document: return "Documents"
        case .other: return "Other"
        }
    }

    /// The six that carry a hue and therefore need a legend entry.
    static let colourful: [FileCategory] = [.image, .video, .audio, .code, .archive, .document]
}

/// Maps filenames to categories, cached by extension.
///
/// `UTType` resolution is slow enough to matter when a layout produces 30,000
/// rectangles, and extensions repeat heavily, so the cache does nearly all the
/// work after the first few hundred entries.
final class FileCategoryClassifier {

    /// Extensions the type database either does not know or classifies
    /// unhelpfully. Source files are the big gap: `.swift` resolves, but plenty
    /// of everyday languages have no registered type.
    private static let codeExtensions: Set<String> = [
        "swift", "m", "mm", "h", "hpp", "c", "cc", "cpp", "cxx", "rs", "go",
        "py", "rb", "js", "mjs", "cjs", "jsx", "ts", "tsx", "java", "kt", "kts",
        "cs", "php", "pl", "pm", "lua", "sh", "bash", "zsh", "fish", "sql",
        "json", "yaml", "yml", "toml", "xml", "plist", "gradle", "cmake",
        "make", "mk", "dockerfile", "vim", "el", "clj", "ex", "exs", "erl",
        "hs", "ml", "scala", "dart", "r", "jl", "nim", "zig", "vue", "svelte",
    ]

    private static let archiveExtensions: Set<String> = [
        "zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "tar", "dmg", "pkg",
        "iso", "sparseimage", "sparsebundle", "zst", "lz4", "cab", "jar",
    ]

    private var cache: [String: FileCategory] = [:]

    func category(for rect: LaidOutRect) -> FileCategory {
        switch rect.kind {
        case .directory, .bundle:
            return .folder
        case .symlink, .other:
            return .other
        case .file:
            return rect.isAggregate ? .other : category(forFileNamed: rect.name)
        }
    }

    func category(forFileNamed name: String) -> FileCategory {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return .other }
        let ext = String(name[name.index(after: dot)...]).lowercased()
        guard !ext.isEmpty, ext.count <= 16 else { return .other }

        if let cached = cache[ext] { return cached }
        let resolved = classify(ext)
        cache[ext] = resolved
        return resolved
    }

    private func classify(_ ext: String) -> FileCategory {
        if Self.codeExtensions.contains(ext) { return .code }
        if Self.archiveExtensions.contains(ext) { return .archive }

        guard let type = UTType(filenameExtension: ext) else { return .other }

        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .sourceCode) || type.conforms(to: .script) { return .code }
        if type.conforms(to: .archive) || type.conforms(to: .diskImage) { return .archive }

        // Document checks come last: `.content` is broad enough to swallow
        // several of the categories above if it is consulted first.
        if type.conforms(to: .pdf) || type.conforms(to: .spreadsheet)
            || type.conforms(to: .presentation) || type.conforms(to: .text)
            || type.conforms(to: .compositeContent) {
            return .document
        }
        return .other
    }
}
