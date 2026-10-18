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
}
