import SwiftUI

/// The verdict of a native check against one store build.
struct NativeVerdictRow: View {
    let target: NativeCheck.Target

    var body: some View {
        switch target.verdict {
        case "same":
            Label("Same native code as the \(target.tag) store build: this can go out as an OTA.", systemImage: "checkmark.seal.fill")
                .foregroundStyle(Tone.success.color)
        case "gitignore-only":
            Label("Only .gitignore differs from the \(target.tag) store build, which doesn't change the native build: this can go out as an OTA.",
                  systemImage: "checkmark.seal.fill")
                .foregroundStyle(Tone.success.color)
        case "native":
            Label("Native changes since the \(target.tag) store build: this needs a new store release, not an OTA.", systemImage: "cpu")
                .foregroundStyle(Tone.warning.color)
        default:
            Label(target.error ?? "The native check failed.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Tone.danger.color)
        }
    }
}

/// What differs from the store build, per Expo's fingerprint, with the commits
/// that changed each source. .gitignore is listed last: it can't change the build.
struct NativeChangesList: View {
    let changes: [NativeChange]
    var limit = 12
    @State private var showAll = false

    private var ordered: [NativeChange] { changes.filter { !$0.isGitignore } + changes.filter(\.isGitignore) }

    var body: some View {
        if !changes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(showAll ? ordered : Array(ordered.prefix(limit))) { change in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: change.isGitignore ? "eye.slash" : "cpu")
                                .foregroundStyle(change.isGitignore ? Color.secondary : Tone.warning.color)
                            Text(change.category).font(.geist(.callout, .semibold))
                            Text(change.detail).font(.code(.caption)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        if change.commits.isEmpty {
                            Text(change.category == "App config"
                                 ? "No commit touched app.json or app.config directly: something the config reads changed (an imported file or an env var)."
                                 : "Changed outside the commits in range (e.g. a dependency resolved differently).")
                                .font(.geist(.caption)).foregroundStyle(.secondary)
                                .padding(.leading, 22)
                        }
                        ForEach(change.commits.prefix(4)) { c in
                            HStack(spacing: 6) {
                                Text(c.sha.prefix(7)).font(.code(.caption)).foregroundStyle(.secondary)
                                Text(c.subject).font(.geist(.caption)).lineLimit(1)
                            }
                            .padding(.leading, 22)
                        }
                        if change.commits.count > 4 {
                            Text("+\(change.commits.count - 4) more commits").font(.geist(.caption)).foregroundStyle(.secondary).padding(.leading, 22)
                        }
                    }
                }
                if ordered.count > limit {
                    Button(showAll ? "Show Fewer" : "Show All \(ordered.count)") { showAll.toggle() }
                        .buttonStyle(.link).font(.geist(.caption))
                }
            }
        }
    }
}
