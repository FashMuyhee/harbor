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
                Image(systemName: "arrow.up.forward.circle.fill").font(.system(size: 30)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Promote \(from) → \(to)").font(.title2.weight(.semibold))
                    Text("Moves what's been tested on \(from) to \(to), so it can go out as an OTA.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            content
                .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)

            HStack {
                if let job = previewJob, job.status != .running {
                    Button("Show Log") { model.showJob(job); dismiss() }.buttonStyle(.link)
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
            Text(result?.fastForward == true
                 ? "\(to) fast-forwards to \(from) on origin. Nothing is rewritten."
                 : "A merge commit is made and pushed to \(to) on origin.")
        }
    }

    @ViewBuilder
    private var content: some View {
        if previewJob == nil || previewJob?.status.isActive == true {
            ProgressView("Comparing \(from) and \(to)…").controlSize(.small)
        } else if let result {
            if !result.ok {
                VStack(alignment: .leading, spacing: 6) {
                    Label(result.error ?? "Couldn't check the branches", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    ForEach(result.conflicts, id: \.self) { Text("• \($0)").font(.callout.monospaced()) }
                }
            } else if result.commits.isEmpty {
                Label("\(to) already has everything on \(from).", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Text("\(result.commits.count) commit\(result.commits.count == 1 ? "" : "s")").font(.headline)
                        Text(result.fastForward ? "fast-forward" : "merge commit")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(.secondary.opacity(0.12), in: .capsule)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(result.commits) { c in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(c.sha.prefix(7)).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    Text(c.subject).font(.callout).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(c.author).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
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
            Label("No result from promote.sh (\(previewJob?.failure ?? "see the log")).", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private func nativeNote(_ result: PromoteResult) -> some View {
        let release = result.lastRelease ?? "the last release"
        if !result.nativeSinceRelease.isEmpty || (result.lastRelease == nil && !result.nativeFiles.isEmpty) {
            let files = result.nativeSinceRelease.isEmpty ? result.nativeFiles : result.nativeSinceRelease
            VStack(alignment: .leading, spacing: 4) {
                Label("Native changes since \(release)", systemImage: "cpu").font(.callout.weight(.semibold)).foregroundStyle(.orange)
                Text("After this, OTAs from \(to) are blocked until the next store release. Fixes for live users go out as hotfixes (OTA → Hotfix a release).")
                    .font(.caption).foregroundStyle(.secondary)
                Text(files.prefix(6).joined(separator: ", ") + (files.count > 6 ? " +\(files.count - 6) more" : ""))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.08), in: .rect(cornerRadius: 8))
        } else if result.lastRelease != nil {
            Label("No native changes since \(release): \(to) can still go out as an OTA.", systemImage: "checkmark.seal.fill")
                .font(.callout).foregroundStyle(.green)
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
