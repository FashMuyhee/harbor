import Foundation
import Observation

/// One app's OTA form, preview and last publish. AppModel keeps one per app, so
/// leaving the OTA tab (to read a run's log in Jobs, or another app) and coming
/// back finds the same options and runs instead of a blank form.
@MainActor @Observable
final class OTADraft {
    var platform = "all"
    var channel = "preview"
    var source: OTATab.Source = .main
    var targets: Set<String> = []
    var pickedCommits: Set<String> = []
    var message = ""
    var critical = false
    var rollout = 100.0
    var cherryPicks = ""
    var forceRuntime = false
    var forceConfirmation = ""
    var skipFingerprint = false
    var showEscapeHatches = false

    /// The dry run, and the exact arguments it ran with (Publish unlocks only
    /// while the form still matches them).
    var previewJobID: UUID?
    var previewArgs: [String] = []
    /// The last publish started from this form.
    var publishJobID: UUID?

    // Changes and Claude review. The task lives here too, so a review keeps
    // going while you look at something else.
    var context: OTAContext?
    var contextArgs: [String] = []
    var review: ClaudeReview?
    var aiTask: Task<Void, Never>?
    var aiActivity: String?
    var aiError: String?

    // Native check (Expo fingerprint against the store build), for the
    // options it ran with, and per hotfix target: which commits on main since
    // that release changed a native source.
    var nativeCheck: NativeCheck?
    var nativeCheckArgs: [String] = []
    /// origin/main against each picked hotfix version (key: the versions,
    /// sorted, comma separated): can all of main go to them, and if not,
    /// which commits on main are native.
    var mainNativeCheck: NativeCheck?
    var mainNativeKey: String?
    var mainCheckTask: Task<Void, Never>?
    var mainCheckActivity: String?
    var mainCheckError: String?
    /// Hotfix: publish all of origin/main (allowed only while the check above
    /// passes) instead of cherry-picked fixes.
    var shipAllOfMain = false
    var nativeTask: Task<Void, Never>?
    var nativeActivity: String?
    var nativeError: String?
}
