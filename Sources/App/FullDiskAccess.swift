import AppKit
import Foundation

/// Detects whether the app has Full Disk Access.
///
/// There is no API that answers this, so the standard approach is to try
/// reading something TCC protects and see what happens. `~/Library/Safari` and
/// the TCC directory itself are the usual probes: both exist on every Mac and
/// both are unreadable without the grant, so a failure is a reliable signal
/// rather than a guess about a missing file.
///
/// ## Sandboxing
///
/// The app is deliberately **not** sandboxed — see `project.yml`. A sandboxed
/// app cannot hold Full Disk Access at all; the sandbox's model is per-file
/// consent, which is fundamentally at odds with "measure every byte on the
/// volume". Shipping this on the App Store would mean:
///
///  - enabling `com.apple.security.app-sandbox` and
///    `com.apple.security.files.user-selected.read-only`;
///  - replacing the volume picker with `NSOpenPanel`, since a scan root would
///    have to be something the user explicitly granted;
///  - wrapping every scan in `startAccessingSecurityScopedResource()` /
///    `stopAccessingSecurityScopedResource()`, and persisting the grant as a
///    security-scoped bookmark (`URL.bookmarkData(options: .withSecurityScope)`)
///    so a rescan does not re-prompt;
///  - accepting that `/System`, other users' homes and most of `/Library`
///    simply become unreadable, so the totals would no longer match `du`.
///
/// Outside the sandbox the only cost is that the user grants access once, in
/// System Settings, and everything reads correctly afterwards.
enum FullDiskAccess {

    private static let probes: [String] = [
        NSHomeDirectory() + "/Library/Application Support/com.apple.TCC",
        NSHomeDirectory() + "/Library/Safari",
    ]

    /// True when at least one protected location is readable.
    ///
    /// Deliberately optimistic: a probe directory that genuinely does not exist
    /// should not be reported as a permission problem, so this only concludes
    /// "denied" when every probe that exists refuses to open.
    static var isGranted: Bool {
        var sawExistingProbe = false
        for path in probes {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
                continue
            }
            sawExistingProbe = true
            if (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil { return true }
        }
        return !sawExistingProbe
    }

    static func openSettings() {
        guard let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }
}
