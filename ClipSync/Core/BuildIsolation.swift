import AppKit
import Foundation

/// Keeps a development build away from the installed app's data.
///
/// Building with `CLIPSYNC_ID_SUFFIX=.dev CLIPSYNC_EXTRA_CONDITIONS=CLIPSYNC_DEV` gives the
/// app its own bundle identifier, preferences, history, logs and pasteboard, and replaces
/// the Keychain with process memory. Production builds are unaffected.
enum BuildIsolation {
#if CLIPSYNC_DEV
    nonisolated static let isDevelopmentBuild = true
#else
    nonisolated static let isDevelopmentBuild = false
#endif

    nonisolated static let productionBundleIdentifier = "com.nishantattrey.ClipSync"

    nonisolated static var logDirectoryName: String {
        isDevelopmentBuild ? "ClipSync-Dev" : "ClipSync"
    }

    static var pasteboard: NSPasteboard {
        isDevelopmentBuild
            ? NSPasteboard(name: NSPasteboard.Name("com.nishantattrey.ClipSync.dev"))
            : .general
    }

    /// Refuses to run a development build that would share the installed app's identity.
    static func verify() {
        guard isDevelopmentBuild else { return }
        precondition(
            Bundle.main.bundleIdentifier != productionBundleIdentifier,
            "Development builds must set CLIPSYNC_ID_SUFFIX so they cannot open real user data."
        )
    }
}
