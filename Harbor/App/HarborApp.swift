import AppKit
import SwiftData
import SwiftUI

@main
struct HarborApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel

    init() {
        BundledFonts.register()
        let container: ModelContainer
        do {
            // Harbor isn't sandboxed, so the default store would be
            // ~/Library/Application Support/default.store, a path every other
            // unsandboxed SwiftData app shares. One of them opening it with its
            // own schema wipes our projects, so keep the store in our folder.
            let folder = URL.applicationSupportDirectory.appending(path: "Harbor", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let config = ModelConfiguration(url: folder.appending(path: "Harbor.store"))
            container = try ModelContainer(for: Project.self, configurations: config)
        } catch {
            fatalError("Couldn't open Harbor's project store: \(error)")
        }
        _model = State(initialValue: AppModel(container: container))
    }

    var body: some Scene {
        WindowGroup("Harbor", id: "main") {
            RootView()
                .environment(model)
                .font(.geist(.body))
                .frame(minWidth: 1040, minHeight: 680)
                .onAppear { appDelegate.model = model }
        }
        .modelContainer(model.container)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Refresh All") { Task { await model.refreshAll() } }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView()
                .environment(model)
                .font(.geist(.body))
        }
    }
}

/// Asks before quitting with jobs in flight, then stops them: scripts run in
/// their own process group, so they'd otherwise keep going without Harbor.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let jobs = model?.jobs, jobs.activeCount > 0 else { return .terminateNow }
        let running = jobs.jobs.filter(\.status.isActive)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = running.count == 1 ? "Cancel “\(running[0].title)” and quit?" : "Cancel \(running.count) jobs and quit?"
        alert.informativeText = running.contains { $0.kind == .build }
            ? "A release stopped mid-way keeps its version tag; run it again or rebuild from the tag."
            : "Running scripts are stopped the same way as Cancel."
        alert.addButton(withTitle: "Cancel Jobs and Quit")
        alert.addButton(withTitle: "Keep Running")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        jobs.cancelAll()
        Task {
            await jobs.waitForRunningJobs(timeout: .seconds(12))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
