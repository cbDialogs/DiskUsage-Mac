import AppKit
import CoreGraphics

enum ColorMode: String, CaseIterable, Identifiable, Sendable {
    case fileType
    case depth
    case modificationAge

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fileType: return "File Type"
        case .depth: return "Depth"
        case .modificationAge: return "Modified"
        }
    }
}

/// Colours for the treemap, in both appearances.
///
/// ## How these were chosen
///
/// Not by eye. A treemap places arbitrary categories side by side, so the
/// relevant separation test is *all pairs*, not just adjacent ones — the harder
/// of the two. The six file-type hues were found by searching OKLCH space under
/// that test and verified with the palette validator:
///
/// - light, surface `#f4f3f1`: worst all-pairs CVD ΔE **14.6**, normal-vision **18.6**
/// - dark, surface `#1c1c1b`: worst all-pairs CVD ΔE **11.6**, normal-vision **15.3**
///
/// Both clear the ΔE ≥ 8 colour-vision target and the ≥ 15 normal-vision floor.
/// For comparison, a naive eight-hue categorical set scores 3.2 / 7.1 on the
/// same test — indistinguishable pairs. Getting there needed the category count
/// held to six: `folder` and `other` are deliberately neutral, which both
/// matches what they mean (structure, and the residual bucket) and frees the
/// budget the six real types need.
///
/// The dark column is *selected* for the dark surface, not an automatic flip of
/// the light one — dark's usable lightness band is narrower (L 0.48–0.67 against
/// 0.43–0.77), so the steps differ.
///
/// Two colours per mode fall below 3:1 against the surface. That is a documented
/// conditional: it obliges visible labelling, which the hover tooltip provides
/// and the Milestone 4 sidebar will reinforce.
///
/// Depth and age are *magnitude*, not identity, so they get a single-hue
/// sequential ramp rather than more categorical hues — a rainbow ramp here would
/// imply category boundaries that do not exist.
enum TreemapPalette {

    struct Resolved {
        var categoryFills: [CGColor]
        var sequentialFills: [CGColor]
        var canvasBackground: CGColor
        var folderStroke: CGColor
        var hairlineStroke: CGColor
        var accent: CGColor
        var tooltipBackground: CGColor
        var tooltipBorder: CGColor
        var tooltipPrimaryText: NSColor
        var tooltipSecondaryText: NSColor
        var freeSpaceFill: CGColor
        var freeSpaceHatch: CGColor
        var unaccountedFill: CGColor
        var unaccountedHatch: CGColor
        var isDark: Bool
    }

    /// Sentinel fill indices for the synthetic capacity nodes, kept out of the
    /// categorical range so they can never be confused with a file type.
    static let freeSpaceFillIndex = -2
    static let unaccountedFillIndex = -3

    // Indexed by FileCategory.rawValue.
    private static let lightCategories = [
        "#dedcd8",  // folder — structural neutral
        "#35c9c2",  // image
        "#7108dc",  // video
        "#8f0272",  // audio
        "#2c90e8",  // code
        "#e62b34",  // archive
        "#daa932",  // document
        "#b9b6b0",  // other — residual neutral
    ]

    private static let darkCategories = [
        "#3a3936",  // folder
        "#14938d",  // image
        "#7108dc",  // video
        "#9d1a7e",  // audio
        "#3496ef",  // code
        "#c52b30",  // archive
        "#b48c2b",  // document
        "#565450",  // other
    ]

    /// Single-hue blue ramp, shallow to deep. Light runs light-to-dark; dark runs
    /// the other way so depth still reads as "more" against its surface. The end
    /// steps are held inside the ordinal contrast limits rather than running the
    /// full sequential range, which is only appropriate for continuous data.
    private static let lightSequential = [
        "#86b6ef", "#6da7ec", "#5598e7", "#3987e5",
        "#2a78d6", "#256abf", "#1c5cab", "#184f95",
    ]

    private static let darkSequential = [
        "#184f95", "#1c5cab", "#256abf", "#2a78d6",
        "#3987e5", "#5598e7", "#6da7ec", "#86b6ef",
    ]

    static var sequentialStepCount: Int { lightSequential.count }

    static func resolved(dark: Bool) -> Resolved {
        Resolved(
            categoryFills: (dark ? darkCategories : lightCategories).map { cgColor($0) },
            sequentialFills: (dark ? darkSequential : lightSequential).map { cgColor($0) },
            canvasBackground: cgColor(dark ? "#1c1c1b" : "#f4f3f1"),
            folderStroke: cgColor(dark ? "#000000" : "#ffffff", alpha: dark ? 0.55 : 0.75),
            hairlineStroke: cgColor(dark ? "#000000" : "#ffffff", alpha: dark ? 0.30 : 0.40),
            accent: NSColor.controlAccentColor.usingColorSpace(.sRGB)?.cgColor
                ?? cgColor("#2c90e8"),
            tooltipBackground: cgColor(dark ? "#2a2a28" : "#ffffff", alpha: 0.97),
            tooltipBorder: cgColor(dark ? "#4a4945" : "#c9c7c1"),
            tooltipPrimaryText: dark ? .white : .black,
            tooltipSecondaryText: dark
                ? NSColor.white.withAlphaComponent(0.62)
                : NSColor.black.withAlphaComponent(0.58),
            // Recessive on purpose: free space is the absence of content, and
            // should never out-shout the files it is being compared against.
            freeSpaceFill: cgColor(dark ? "#232322" : "#eae8e4"),
            freeSpaceHatch: cgColor(dark ? "#4a4945" : "#c6c3bc"),
            unaccountedFill: cgColor(dark ? "#2e2a22" : "#efe9dc"),
            unaccountedHatch: cgColor(dark ? "#6b5c3c" : "#c2ae82"),
            isDark: dark)
    }

    /// Which fill a rectangle takes, as an index into the mode's table. Returning
    /// an index rather than a colour is what lets the renderer batch every
    /// rectangle sharing a fill into one Core Graphics call.
    static func fillIndex(
        for rect: LaidOutRect,
        category: FileCategory,
        mode: ColorMode,
        referenceEpoch: Int32,
        maximumDepth: Int32
    ) -> Int {
        // Synthetic capacity nodes are never coloured by type, depth or age —
        // none of those mean anything for "space that holds no files".
        if rect.flags.contains(.freeSpace) { return freeSpaceFillIndex }
        if rect.flags.contains(.unaccounted) { return unaccountedFillIndex }

        switch mode {
        case .fileType:
            return Int(category.rawValue)

        case .depth:
            guard !rect.isDirectoryLikeKind else { return -1 }
            // Normalised against the depth actually on screen rather than used
            // as a raw index. Real trees put most files five or more levels
            // down, so a direct mapping pins nearly everything to the darkest
            // step and the ramp stops saying anything. The cost is that the
            // scale is relative to the current view and reslides on drill-down,
            // which for "how deep is this nested" is the more useful reading.
            let span = Double(max(1, maximumDepth - 1))
            let normalised = Double(max(0, rect.depth - 1)) / span
            let step = Int((normalised * Double(sequentialStepCount - 1)).rounded())
            return min(max(step, 0), sequentialStepCount - 1)

        case .modificationAge:
            guard !rect.isDirectoryLikeKind else { return -1 }
            guard rect.modifiedEpoch != FileNode.unknownDate else { return 0 }
            // Buckets roughly double: a week, a month, a quarter, a year, and so on.
            let days = max(0, Double(referenceEpoch - rect.modifiedEpoch) / 86_400)
            let bucket = Int((log2(max(days, 1) / 7 + 1)).rounded(.down))
            return min(max(bucket, 0), sequentialStepCount - 1)
        }
    }

    private static func cgColor(_ hex: String, alpha: CGFloat = 1) -> CGColor {
        var value: UInt64 = 0
        Scanner(string: hex.replacingOccurrences(of: "#", with: "")).scanHexInt64(&value)
        return CGColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: alpha)
    }
}
