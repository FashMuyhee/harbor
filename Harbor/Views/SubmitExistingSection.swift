import SwiftUI

/// Release tab section: send a build release.sh already made to the stores
/// again (`scripts/submit.sh`), e.g. after a submit failed. No rebuild.
struct SubmitExistingSection: View {
    @Environment(AppModel.self) private var model
    let project: Project

    @State private var pickedVersion: String?
    @State private var platform = "android"
    @State private var track = "internal"
    @State private var previewJobID: UUID?
    @State private var previewArgs: [String] = []
    @State private var confirming = false

    private var versions: [String] { Array((model.status.reports[project.id]?.git.releasedVersions ?? []).prefix(4)) }
    private var version: String? { pickedVersion ?? versions.first }

    private var args: [String] {
        ["--version", version ?? "", "--platform", platform, "--track", track]
    }

    private var previewJob: Job? { model.jobs.job(id: previewJobID) }
    private var previewIsCurrent: Bool { previewJob != nil && previewArgs == args }
    private var canRun: Bool {
        previewIsCurrent && previewJob?.status == .succeeded && previewJob?.releaseResult?.ok == true
    }

    var body: some View {
        if project.hasScript("submit.sh"), !versions.isEmpty {
            Section {
                Picker("Version", selection: Binding(get: { version ?? "" }, set: { pickedVersion = $0 })) {
                    ForEach(versions, id: \.self) { Text($0).tag($0) }
                }
                Picker("Platforms", selection: $platform) {
                    Text("iOS + Android").tag("all")
                    Text("iOS").tag("ios")
                    Text("Android").tag("android")
                }
                Picker("Play track", selection: $track) {
                    Text("Internal testing").tag("internal")
                    Text("Production").tag("production")
                }
                HStack {
                    Button("Preview (dry run)", systemImage: "eye") { preview() }
                    Spacer()
                    if previewJob != nil && !previewIsCurrent {
                        Text("Options changed, preview again.").font(.caption).foregroundStyle(.orange)
                    }
                    Button("Submit…", systemImage: "paperplane.fill") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canRun)
                        .opacity(canRun ? 1 : 0.45)
                }
                if let job = previewJob {
                    HStack {
                        PreviewResultView(job: job)
                        Spacer()
                        Button("Open in Jobs") { model.showJob(job) }.buttonStyle(.link)
                        Button("Clear") { previewJobID = nil; previewArgs = [] }.buttonStyle(.link)
                    }
                    LogView(job: job).frame(minHeight: 140, maxHeight: 220)
                }
            } header: {
                Text("Submit an existing build")
            } footer: {
                Text("Uploads build/<platform>-<version> from an earlier release again, for when a submit failed after a good build. Nothing is rebuilt, bumped, tagged or pushed.")
            }
            .confirmationDialog("Submit \(version ?? "") to \(track)?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Submit") { run() }
            } message: {
                Text("\(platform == "all" ? "iOS and Android" : platform) · \(track == "internal" ? "TestFlight / Play internal testing" : "TestFlight / Play PRODUCTION")")
            }
        }
    }

    private func preview() {
        previewArgs = args
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .preview, title: "Submit preview \(version ?? "")",
                                         script: "scripts/submit.sh", args: args + ["--dry-run"]))
        previewJobID = job.id
    }

    private func run() {
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .build, title: "Submit \(version ?? "") (\(track))",
                                         script: "scripts/submit.sh", args: args + ["--yes"]))
        model.showJob(job)
    }
}
