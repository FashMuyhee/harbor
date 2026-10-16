import SwiftData
import SwiftUI

@main
struct HarborApp: App {
    @State private var model: AppModel

    init() {
        let container: ModelContainer
        do {
            container = try ModelContainer(for: Project.self)
        } catch {
            fatalError("Couldn't open Harbor's project store: \(error)")
        }
        _model = State(initialValue: AppModel(container: container))
    }

    var body: some Scene {
        WindowGroup("Harbor", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 620)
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
        }
    }
}
