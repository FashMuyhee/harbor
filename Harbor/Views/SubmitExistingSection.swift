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
    /// Platforms that passed the last Check; Upload sends only these.
    @State private var outcome = CheckOutcome()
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
    /// What Upload will do: the chosen platforms that passed the check.
    private var uploadable: StoreUpload.Plan? {
        guard var p = plan, checkIsCurrent, let job = checkJob, !job.status.isActive else { return nil }
        p.ios = p.ios && outcome.passed.contains("ios")
        p.android = p.android && outcome.passed.contains("android")
        return p.ios || p.android ? p : nil
    }
    private var skipped: [String] {
        guard let p = plan, let u = uploadable else { return [] }
        return [p.ios && !u.ios ? "iOS" : nil, p.android && !u.android ? "Android" : nil].compactMap(\.self)
    }
    private var canRun: Bool { uploadable != nil && missing.isEmpty }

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
                            Label("build/\(artifact(p)?.lastPathComponent ?? "?") not found", systemImage: "xmark.octagon.fill").foregroundStyle(Tone.danger.color)
                        }
                    }
                }
                HStack {
                    Button("Check", systemImage: "checklist") { if let p = plan { start(p, commit: false) } }
                        .help("Validate the upload with each store without changing anything")
                        .disabled(!missing.isEmpty)
                    Spacer()
                    if checkJob != nil && !checkIsCurrent {
                        Label("Options changed, check again", systemImage: "arrow.triangle.2.circlepath").font(.geist(.caption, .medium)).foregroundStyle(Tone.warning.color)
                    } else if !skipped.isEmpty {
                        Label("\(skipped.joined(separator: " and ")) failed the check; Upload skips it", systemImage: "xmark.octagon.fill").font(.geist(.caption, .medium)).foregroundStyle(Tone.danger.color)
                    }
                    Button("Upload…", systemImage: "paperplane.fill") { confirming = true }
                        .help(canRun ? "Upload the builds that passed Check" : "Run Check first")
                        .buttonStyle(.borderedProminent)
                        .disabled(!canRun)
                        .opacity(canRun ? 1 : 0.45)
                }
                if let job = checkJob {
                    HStack {
                        JobStatusIcon(status: job.status)
                        Text("Check").font(.geist(.callout, .semibold))
                        Spacer()
                        IconButton("Open in Jobs", systemImage: "arrow.up.forward.square", help: "Open this check in Jobs") { model.showJob(job) }
                        IconButton("Clear", systemImage: "xmark.circle", help: "Hide this check (it stays in Jobs)") { checkJobID = nil; checkedPlan = nil }
                    }
                    LogView(job: job).frame(minHeight: 140, maxHeight: 220)
                }
            } header: {
                FormHeader(title: "Upload an existing build", systemImage: "arrow.up.doc", subtitle: "Retry an upload without rebuilding", tone: .info)
            } footer: {
                Text("Uploads build/<platform>-<version> from an earlier release, for when an upload failed after a good build. Check uploads the Android bundle into a Play edit, validates it and discards it, and checks the iOS build isn't in App Store Connect yet. Each platform goes ahead on its own. Nothing is rebuilt, bumped, tagged or pushed.")
            }
            .confirmationDialog("Upload \(version ?? "") to \(track)?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Upload") { if let u = uploadable { start(u, commit: true) } }
            } message: {
                Text(summary)
            }
        }
    }

    private var summary: String {
        guard let plan = uploadable else { return "" }
        return [plan.ios ? "App Store: upload to TestFlight." : nil,
                plan.android ? "Google Play: \(track == "internal" ? "internal testing" : "PRODUCTION") at 100%." : nil,
                skipped.isEmpty ? nil : "Skipped (failed the check): \(skipped.joined(separator: ", "))."]
            .compactMap(\.self).joined(separator: "\n")
    }

    private func start(_ plan: StoreUpload.Plan, commit: Bool) {
        let outcome = CheckOutcome()
        if !commit { self.outcome = outcome }
        var record: (@MainActor (String) -> Void)?
        if !commit { record = { platform in outcome.passed.insert(platform) } }
        let job = StoreUpload.enqueue(plan, project: project.ref, jobs: model.jobs, commit: commit, passed: record)
        if commit {
            model.showJob(job)
        } else {
            checkJobID = job.id
            checkedPlan = plan
        }
    }
}
