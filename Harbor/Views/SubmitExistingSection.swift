import SwiftUI

/// Release tab section: upload a build release.sh already made
/// (build/<platform>-<version>) to the stores from Harbor itself, e.g. after
/// an upload failed. No rebuild. Check validates; Upload acts.
struct SubmitExistingSection: View {
    @Environment(AppModel.self) private var model
    let project: Project

    @State private var pickedVersion: String?
    @State private var platform = "android"
    @State private var track = "internal"
    @State private var releaseNotes = ""
    @State private var checkJobID: UUID?
    @State private var checkedPlan: StoreUpload.Plan?
    @State private var confirming = false

    private var versions: [String] { Array((model.status.reports[project.id]?.git.releasedVersions ?? []).prefix(4)) }
    private var version: String? { pickedVersion ?? versions.first }

    private func artifact(_ p: String) -> URL? {
        version.map { StoreUpload.artifact(repoPath: project.repoPath, platform: p, version: $0) }
    }

    private var plan: StoreUpload.Plan? {
        guard let version else { return nil }
        let local = LocalVersionFile.read(repoPath: project.repoPath)
        return StoreUpload.Plan(
            version: version, ios: platform != "android" && project.supportsIOS, android: platform != "ios" && project.supportsAndroid,
            track: track, releaseNotes: releaseNotes,
            expectedVersionCode: local?.version == version ? local?.androidVersionCode : nil)
    }

    private var missing: [String] {
        guard let plan else { return [] }
        return [plan.ios ? "ios" : nil, plan.android ? "android" : nil].compactMap(\.self)
            .filter { p in artifact(p).flatMap(StoreUpload.fileSize) == nil }
    }

    private var checkJob: Job? { model.jobs.job(id: checkJobID) }
    private var checkIsCurrent: Bool { checkJob != nil && checkedPlan == plan }
    private var canRun: Bool { checkIsCurrent && checkJob?.status == .succeeded && missing.isEmpty }

    var body: some View {
        if !versions.isEmpty {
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
                .disabled(platform == "ios")
                if platform != "ios" {
                    TextField("Play release notes", text: $releaseNotes, prompt: Text("Optional"), axis: .vertical)
                        .lineLimit(1...4)
                }
                ForEach(["ios", "android"].filter { platform == "all" || platform == $0 }, id: \.self) { p in
                    LabeledContent(p == "ios" ? "iOS build" : "Android build") {
                        if let url = artifact(p), let size = StoreUpload.fileSize(url) {
                            Text("\(url.lastPathComponent) · \(StoreUpload.byteCount(size))").foregroundStyle(.secondary)
                        } else {
                            Text("build/\(artifact(p)?.lastPathComponent ?? "?") not found").foregroundStyle(.orange)
                        }
                    }
                }
                HStack {
                    Button("Check", systemImage: "checklist") { start(commit: false) }
                        .disabled(!missing.isEmpty)
                    Spacer()
                    if checkJob != nil && !checkIsCurrent {
                        Text("Options changed, check again.").font(.caption).foregroundStyle(.orange)
                    }
                    Button("Upload…", systemImage: "paperplane.fill") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canRun)
                        .opacity(canRun ? 1 : 0.45)
                }
                if let job = checkJob {
                    HStack {
                        JobStatusIcon(status: job.status)
                        Text("Check").font(.callout.weight(.semibold))
                        Spacer()
                        Button("Open in Jobs") { model.showJob(job) }.buttonStyle(.link)
                        Button("Clear") { checkJobID = nil; checkedPlan = nil }.buttonStyle(.link)
                    }
                    LogView(job: job).frame(minHeight: 140, maxHeight: 220)
                }
            } header: {
                Text("Upload an existing build")
            } footer: {
                Text("Uploads build/<platform>-<version> from an earlier release, for when an upload failed after a good build. Check uploads the Android bundle into a Play edit, validates it and discards it, and checks the iOS build isn't in App Store Connect yet. Nothing is rebuilt, bumped, tagged or pushed.")
            }
            .confirmationDialog("Upload \(version ?? "") to \(track)?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Upload") { start(commit: true) }
            } message: {
                Text(summary)
            }
        }
    }

    private var summary: String {
        guard let plan else { return "" }
        return [plan.ios ? "App Store: upload to TestFlight." : nil,
                plan.android ? "Google Play: \(track == "internal" ? "internal testing" : "PRODUCTION") at 100%." : nil]
            .compactMap(\.self).joined(separator: "\n")
    }

    private func start(commit: Bool) {
        guard let plan else { return }
        let job = StoreUpload.enqueue(plan, project: project.ref, jobs: model.jobs, commit: commit)
        if commit {
            model.showJob(job)
        } else {
            checkJobID = job.id
            checkedPlan = plan
        }
    }
}
