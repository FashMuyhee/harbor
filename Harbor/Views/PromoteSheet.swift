import SwiftUI

/// Promote dev → main: a dry run shows what would move and whether it brings
/// native changes, then one confirmed click pushes it (scripts/promote.sh).
struct PromoteSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let project: Project
    var from = "dev"
    var to = "main"

    @State private var previewJobID: UUID?
    @State private var confirming = false

    private var previewJob: Job? { model.jobs.job(id: previewJobID) }
    private var result: PromoteResult? { previewJob?.promoteResult }
    private var busy: Bool { model.jobs.hasActiveJob(for: project.id, kinds: [.build, .ota]) }
    private var canPromote: Bool {
        guard let result, result.ok, previewJob?.status == .succeeded else { return false }
        return !result.commits.isEmpty && !busy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                IconBadge(systemImage: "arrow.triangle.merge", tone: .accent, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Promote \(from) → \(to)").font(.geist(.title2, .semibold))
                    Text("Moves what's been tested on \(from) to \(to), so it can go out as an OTA.")
                        .font(.geist(.callout)).foregroundStyle(.secondary)
                }
            }

            content
                .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)

            HStack {
                if let job = previewJob, job.status != .running {
                    Button("Show Log") { model.showJob(job); dismiss() }.buttonStyle(.link)
                        .help("Open the dry run's log in Jobs")
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Promote \(result?.commits.count ?? 0) Commit\(result?.commits.count == 1 ? "" : "s")…") { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canPromote)
            }
        }
        .padding(22)
        .frame(width: 580)
        .task { preview() }
        .confirmationDialog("Push \(result?.commits.count ?? 0) commit(s) from \(from) to \(to)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Promote") { run() }
        } message: {
            let pushFirst = (result?.fromUnpushed ?? 0) > 0 ? "Your local \(from) is pushed to origin first. " : ""
            Text(pushFirst + (result?.fastForward == true
                 ? "\(to) fast-forwards to \(from) on origin. Nothing is rewritten."
                 : "A merge commit is made and pushed to \(to) on origin."))
        }
    }

    @ViewBuilder
    private var content: some View {
        if previewJob == nil || previewJob?.status.isActive == true {
            LoadingView("Comparing \(from) and \(to)…")
        } else if let result {
            if !result.ok {
                Notice(.danger, result.error ?? "Couldn't check the branches",
                       message: result.conflicts.isEmpty ? nil : "Conflicts:\n" + result.conflicts.map { "• \($0)" }.joined(separator: "\n"))
            } else if result.commits.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    if (result.uncommitted ?? 0) > 0 {
                        Notice(.warning, "Nothing committed to promote yet",
                               message: "\(to) already has every commit on \(from), but \(uncommittedText(result)). Commit them to \(from), then check again.") {
                            Button("Check Again", systemImage: "arrow.clockwise") { preview() }.controlSize(.small).padding(.top, 4)
                        }
                    } else {
                        Notice(.success, "\(to) already has everything on \(from)", message: "Nothing to promote.")
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    localNotes(result)
                    HStack(spacing: 8) {
                        Text("\(result.commits.count) commit\(result.commits.count == 1 ? "" : "s")").font(.geist(.headline))
                        Text(result.fastForward ? "fast-forward" : "merge commit")
                            .font(.geist(.caption, .semibold))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(.secondary.opacity(0.12), in: .capsule)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(result.commits) { c in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(c.sha.prefix(7)).font(.code(.caption)).foregroundStyle(.secondary)
                                    Text(c.subject).font(.geist(.callout)).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(c.author).font(.geist(.caption)).foregroundStyle(.tertiary).lineLimit(1)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                    nativeNote(result)
                }
            }
        } else {
            Notice(.danger, "No result from promote.sh", message: previewJob?.failure ?? "See the log for what went wrong.")
        }
    }

    private func uncommittedText(_ result: PromoteResult) -> String {
        let n = result.uncommitted ?? 0
        return "\(n) file\(n == 1 ? " has" : "s have") uncommitted changes\(result.checkedOut.map { " on \($0)" } ?? "")"
    }

    /// What local-first changes about this promotion: unpushed commits that go
    /// out with it, a local branch that's behind, uncommitted work left out.
    @ViewBuilder
    private func localNotes(_ result: PromoteResult) -> some View {
        let unpushed = result.fromUnpushed ?? 0, behind = result.fromBehind ?? 0
        let toUnpushed = result.toUnpushed ?? 0, uncommitted = result.uncommitted ?? 0
        if unpushed + behind + toUnpushed + uncommitted > 0 {
            VStack(alignment: .leading, spacing: 5) {
                if unpushed > 0 {
                    Label("Includes \(unpushed) local commit\(unpushed == 1 ? "" : "s") not on origin/\(from) yet. \(from) is pushed first.",
                          systemImage: "arrow.up.circle")
                }
                if behind > 0 {
                    Label("Your local \(from) is \(behind) commit\(behind == 1 ? "" : "s") behind origin/\(from); promoting origin/\(from).",
                          systemImage: "arrow.down.circle")
                }
                if toUnpushed > 0 {
                    Label("Local \(to) has \(toUnpushed) unpushed commit\(toUnpushed == 1 ? "" : "s"); they go out with this.",
                          systemImage: "arrow.up.circle")
                }
                if uncommitted > 0 {
                    Label("\(uncommittedText(result).prefix(1).uppercased() + uncommittedText(result).dropFirst()). They aren't promoted.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Tone.warning.color)
                }
            }
            .font(.geist(.caption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func nativeNote(_ result: PromoteResult) -> some View {
        if let native = result.native {
            VStack(alignment: .leading, spacing: 8) {
                NativeVerdictRow(target: native).font(.geist(.callout, .medium))
                if native.isNative {
                    Text("After this, OTAs from \(to) are blocked until the next store release. Fixes for live users go out as hotfixes (OTA → Hotfix a release).")
                        .font(.geist(.caption)).foregroundStyle(.secondary)
                }
                NativeChangesList(changes: native.changes, limit: 6)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((native.isNative ? Tone.warning : Tone.success).color.opacity(0.08), in: .rect(cornerRadius: Radius.medium))
        } else if result.lastRelease == nil {
            Label("No release tag yet, so there's no store build to compare with.", systemImage: "info.circle")
                .font(.geist(.caption)).foregroundStyle(.secondary)
        }
    }

    private func preview() {
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .preview, title: "Promote preview \(from) → \(to)",
                                         script: "scripts/promote.sh", args: ["--from", from, "--to", to, "--dry-run"]))
        previewJobID = job.id
    }

    private func run() {
        // Harbor asked for confirmation itself, so the script gets --yes.
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .ota, title: "Promote \(from) → \(to)",
                                         script: "scripts/promote.sh", args: ["--from", from, "--to", to, "--yes"]))
        model.showJob(job)
        dismiss()
    }
}
