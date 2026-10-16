import SwiftUI

struct ProjectDetailView: View {
    @Environment(AppModel.self) private var model
    let project: Project

    enum Tab: String, CaseIterable, Identifiable {
        case status = "Status", release = "Release", ota = "OTA", settings = "Settings"
        var id: String { rawValue }
    }

    @State private var tab: Tab = .status

    var body: some View {
        Group {
            switch tab {
            case .status: StatusTab(project: project)
            case .release: ReleaseTab(project: project)
            case .ota: OTATab(project: project)
            case .settings: ProjectSettingsTab(project: project)
            }
        }
        .navigationTitle(project.name)
        .navigationSubtitle(project.displayPath)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Section", selection: $tab) {
                    ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            ToolbarItem {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh(project) } }
                    .disabled(model.isRefreshing(project.id))
            }
        }
    }
}

// MARK: - Status

struct StatusTab: View {
    @Environment(AppModel.self) private var model
    let project: Project

    var body: some View {
        let report = model.status.reports[project.id]
        let store = model.store.snapshots[project.id]
        Form {
            if let error = model.status.errors[project.id] {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }

            Section("Local") {
                LabeledContent("Version", value: report?.local.summary ?? "—")
                if let git = report?.git {
                    LabeledContent("Branch", value: "\(git.branch) @ \(Fmt.shortSHA(git.head))\(git.dirty ? " · uncommitted changes" : "")")
                }
                LabeledContent("Status fetched", value: Fmt.relative(project.statusFetchedAt))
            }

            Section("Stores") {
                if project.supportsIOS {
                    LabeledContent("App Store") { IOSStoreSummary(store: store) }
                    if let builds = store?.ios?.builds, !builds.isEmpty {
                        LabeledContent("Latest uploads") {
                            VStack(alignment: .trailing, spacing: 2) {
                                ForEach(builds.prefix(3)) { b in
                                    Text("\(b.version ?? "?") (\(b.buildNumber)) · \(Fmt.state(b.processingState)) · \(Fmt.relative(Fmt.date(b.uploadedDate)))")
                                        .font(.caption)
                                }
                            }
                        }
                    }
                }
                if project.supportsAndroid {
                    LabeledContent("Google Play") { PlayStoreSummary(store: store) }
                }
                LabeledContent("Store data fetched", value: Fmt.relative(store?.fetchedAt))
            }

            if let report {
                Section("Releases") {
                    if report.git.releaseBranches.isEmpty && report.git.tags.isEmpty {
                        Text("No vX.Y.Z tags or release/* branches yet.").foregroundStyle(.secondary)
                    }
                    ForEach(report.git.releaseBranches) { rb in
                        LabeledContent(rb.branch) {
                            Text([rb.local == nil ? nil : "local", rb.remote == nil ? nil : "origin"].compactMap(\.self).joined(separator: " + ")
                                 + " · " + Fmt.relative(Fmt.date(rb.date)))
                        }
                    }
                    if !report.git.tags.isEmpty {
                        LabeledContent("Tags", value: report.git.tags.map(\.tag).joined(separator: ", "))
                    }
                }

                Section("EAS builds") {
                    if let error = report.eas?.builds.errorMessage {
                        Text(error).foregroundStyle(.orange).font(.caption)
                    }
                    ForEach(report.builds) { b in
                        LabeledContent {
                            Text("\(Fmt.state(b.status)) · \(Fmt.relative(Fmt.date(b.createdAt)))")
                        } label: {
                            Text("\(b.platform) \(b.appVersion ?? "?") (\(b.buildNumber ?? "?"))")
                            Text("\(b.profile ?? "—") · \(b.channel ?? "—")")
                        }
                    }
                }

                Section("OTA updates") {
                    if let error = report.eas?.updates.errorMessage {
                        Text(error).foregroundStyle(.orange).font(.caption)
                    }
                    ForEach(report.channels) { channel in
                        DisclosureGroup {
                            ForEach(channel.runtimes) { runtime in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Runtime \(runtime.runtimeVersion)").font(.caption.weight(.semibold))
                                    ForEach(runtime.updates) { u in
                                        HStack(alignment: .firstTextBaseline) {
                                            Text(u.title).lineLimit(1)
                                            Spacer()
                                            Text("\(u.platforms.joined(separator: "+")) · \(u.ageText)")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        } label: {
                            LabeledContent(channel.channel) {
                                Text(channel.latest.map { "\($0.title) · \($0.ageText)" } ?? "—").lineLimit(1)
                            }
                        }
                    }
                }
            } else if model.status.loading.contains(project.id) {
                ProgressView("Running status.sh…")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Release

struct ReleaseTab: View {
    @Environment(AppModel.self) private var model
    let project: Project

    enum VersionChoice: Hashable { case bump(SemVer.Part), exact }

    @State private var versionChoice: VersionChoice = .bump(.patch)
    @State private var exactVersion = ""
    @State private var platform = "all"
    @State private var submit = true
    /// Defaults to internal: a production submission should be a deliberate choice.
    @State private var track = "internal"
    @State private var push = true
    @State private var previewJobID: UUID?
    @State private var previewArgs: [String] = []
    @State private var confirming = false

    private var local: LocalVersionFile? { LocalVersionFile.read(repoPath: project.repoPath) }

    private var targetVersion: String? {
        switch versionChoice {
        case .bump(let part): local.flatMap { SemVer($0.version) }?.bumped(part).description
        case .exact: SemVer(exactVersion)?.description
        }
    }

    private var args: [String] {
        var a: [String]
        switch versionChoice {
        case .bump(let part): a = ["--bump", part.rawValue]
        case .exact: a = ["--version", exactVersion.trimmingCharacters(in: .whitespaces)]
        }
        a += ["--platform", platform]
        if submit { a += ["--track", track] } else { a.append("--no-submit") }
        if !push { a.append("--no-push") }
        return a
    }

    private var previewJob: Job? { model.jobs.job(id: previewJobID) }
    private var previewIsCurrent: Bool { previewJob != nil && previewArgs == args }
    private var canRun: Bool {
        previewIsCurrent && previewJob?.status == .succeeded && previewJob?.releaseResult?.ok == true
            && !model.jobs.hasActiveJob(for: project.id, kinds: [.build])
    }

    var body: some View {
        if !project.hasScript("release.sh") {
            ContentUnavailableView("scripts/release.sh not found", systemImage: "hammer",
                                   description: Text("Add the release script to this repo first (Phase 3)."))
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            Section("Version") {
                Picker("Version", selection: $versionChoice) {
                    ForEach(SemVer.Part.allCases) { Text($0.rawValue.capitalized).tag(VersionChoice.bump($0)) }
                    Text("Exact").tag(VersionChoice.exact)
                }
                .pickerStyle(.segmented)
                if versionChoice == .exact {
                    TextField("Version", text: $exactVersion, prompt: Text("X.Y.Z"))
                }
                if let local {
                    LabeledContent("Result") {
                        Text("\(local.version) → \(targetVersion ?? "?")   ·   iOS \(local.iosBuildNumber) → \((Int(local.iosBuildNumber) ?? 0) + 1)   ·   Android \(local.androidVersionCode) → \(local.androidVersionCode + 1)")
                            .monospacedDigit()
                    }
                }
            }

            Section("Build & submit") {
                Picker("Platforms", selection: $platform) {
                    Text("iOS + Android").tag("all")
                    Text("iOS").tag("ios")
                    Text("Android").tag("android")
                }
                Toggle("Submit to the stores", isOn: $submit)
                Picker("Play track", selection: $track) {
                    Text("Internal testing").tag("internal")
                    Text("Production").tag("production")
                }
                .disabled(!submit)
                Toggle("Push commit, tag and release branch to origin", isOn: $push)
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Button("Preview (dry run)", systemImage: "eye") { preview() }
                    Spacer()
                    if previewJob != nil && !previewIsCurrent {
                        Text("Options changed, preview again.").font(.caption).foregroundStyle(.orange)
                    }
                    Button("Run Release…", systemImage: "hammer.fill") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canRun)
                }
            } footer: {
                Text("The dry run checks the tree, branch, toolchain and keys, and prints every command. Run is enabled once it passes with these exact options.")
            }

            if let job = previewJob {
                Section {
                    PreviewResultView(job: job)
                    LogView(job: job).frame(minHeight: 240)
                } header: {
                    HStack {
                        Text("Preview")
                        Spacer()
                        Button("Open in Jobs") { model.showJob(job) }.buttonStyle(.link)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Release \(targetVersion ?? "")?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Release \(targetVersion ?? "")") { run() }
        } message: {
            Text(summary)
        }
    }

    private var summary: String {
        let v = targetVersion ?? "the new version"
        var s = "Commits and tags v\(v)"
        s += push ? ", pushes to origin, " : " locally (no push), "
        s += "then builds \(platform == "all" ? "iOS and Android" : platform) on this Mac with eas build --local."
        if submit {
            let stores = [platform != "android" ? "TestFlight" : nil,
                          platform != "ios" ? "Play \(track == "internal" ? "internal testing" : "PRODUCTION")" : nil]
                .compactMap(\.self).joined(separator: " and ")
            s += " Submits to \(stores)."
        }
        return s
    }

    private func preview() {
        previewArgs = args
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .preview, title: "Release preview \(targetVersion ?? "")",
                                         script: "scripts/release.sh", args: args + ["--dry-run"]))
        previewJobID = job.id
    }

    private func run() {
        // Harbor asked for confirmation itself, so the script gets --yes.
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .build, title: "Release \(targetVersion ?? "")",
                                         script: "scripts/release.sh", args: args + ["--yes"]))
        model.showJob(job)
    }
}

struct PreviewResultView: View {
    let job: Job

    var body: some View {
        switch job.status {
        case .queued, .running, .cancelling:
            ProgressView("Running preflight…").controlSize(.small)
        default:
            if let result = job.releaseResult {
                if result.ok {
                    Label("Preflight passed: \(result.previousVersion ?? "?") → \(result.version ?? "?")", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(result.error ?? "Preflight failed", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                        ForEach(result.preflightProblems ?? [], id: \.self) { problem in
                            Text("• \(problem)").font(.callout)
                        }
                    }
                }
            } else {
                Label("No result from the script (\(job.failure ?? job.status.rawValue)).", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
    }
}

// MARK: - OTA

struct OTATab: View {
    @Environment(AppModel.self) private var model
    let project: Project

    @State private var platform = "all"
    @State private var channel = "preview"
    @State private var useCurrent = false
    @State private var targets: Set<String> = []
    @State private var message = ""
    @State private var critical = false
    @State private var rollout = 100.0
    @State private var cherryPicks = ""
    @State private var forceRuntime = false
    @State private var forceConfirmation = ""
    @State private var previewJobID: UUID?
    @State private var previewArgs: [String] = []
    @State private var confirming = false

    private var versions: [String] {
        Array((model.status.reports[project.id]?.git.releaseBranches ?? []).map(\.version).prefix(4))
    }

    private var args: [String] {
        var a: [String] = useCurrent && !forceRuntime ? ["--current"] : ["--targets", targets.sorted().joined(separator: ",")]
        a += ["--platform", platform, "--channel", channel, "--message", message.trimmingCharacters(in: .whitespacesAndNewlines)]
        if critical { a.append("--critical") }
        if rollout < 100 { a += ["--rollout", String(Int(rollout))] }
        let shas = cherryPicks.split(whereSeparator: { $0 == "," || $0.isWhitespace }).joined(separator: ",")
        if !shas.isEmpty { a += ["--cherry-pick", shas] }
        if forceRuntime { a.append("--force-runtime") }
        return a
    }

    /// ota.sh asks for the version to be typed even with --yes; without a TTY it
    /// reads it from this variable instead (agreed interface for Phase 4).
    private var extraEnv: [String: String] {
        forceRuntime ? ["OTA_FORCE_RUNTIME_CONFIRM": forceConfirmation.trimmingCharacters(in: .whitespaces)] : [:]
    }

    private var isValid: Bool {
        let hasTargets = (useCurrent && !forceRuntime) || !targets.isEmpty
        let forceOK = !forceRuntime || forceConfirmation.trimmingCharacters(in: .whitespaces) == targets.sorted().joined(separator: ",")
        return hasTargets && forceOK && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var previewJob: Job? { model.jobs.job(id: previewJobID) }
    private var previewIsCurrent: Bool { previewJob != nil && previewArgs == args }
    private var canRun: Bool { isValid && previewIsCurrent && previewJob?.status == .succeeded }

    var body: some View {
        if !project.hasScript("ota.sh") {
            ContentUnavailableView("scripts/ota.sh not found", systemImage: "arrow.up.circle",
                                   description: Text("OTA publishing needs the Phase 4 script in this repo."))
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            Section("Where") {
                Picker("Platforms", selection: $platform) {
                    Text("iOS + Android").tag("all")
                    Text("iOS").tag("ios")
                    Text("Android").tag("android")
                }
                Picker("Channel", selection: $channel) {
                    Text("preview").tag("preview")
                    Text("production").tag("production")
                }
                .pickerStyle(.segmented)
            }

            Section("Native versions") {
                Toggle("Current main (its own runtime)", isOn: $useCurrent).disabled(forceRuntime)
                if versions.isEmpty {
                    Text("No release/* branches yet. Run a release first.").foregroundStyle(.secondary)
                }
                ForEach(versions, id: \.self) { v in
                    Toggle("release/\(v)", isOn: Binding(
                        get: { targets.contains(v) },
                        set: { if $0 { targets.insert(v) } else { targets.remove(v) } }))
                    .disabled(useCurrent && !forceRuntime)
                }
            }

            Section("Update") {
                TextField("Message", text: $message, prompt: Text("What changed"), axis: .vertical)
                Toggle("Critical: apply on this launch", isOn: $critical)
                LabeledContent("Rollout") {
                    HStack {
                        Slider(value: $rollout, in: 1...100, step: 1)
                        Text("\(Int(rollout))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                }
                TextField("Cherry-pick commits", text: $cherryPicks, prompt: Text("Optional SHAs, comma separated"))
            }

            Section {
                DisclosureGroup("Force runtime (escape hatch)") {
                    Label("Publishes the current main JS to the selected older runtime(s). Only safe for pure-JS changes that the installed binary can run. A mistake can crash every user on that version.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                    Toggle("Force runtime", isOn: $forceRuntime)
                    if forceRuntime {
                        TextField("Type \(targets.sorted().joined(separator: ",")) to confirm", text: $forceConfirmation)
                    }
                }
            }

            Section {
                HStack {
                    Button("Preview (dry run)", systemImage: "eye") { preview() }.disabled(!isValid)
                    Spacer()
                    if previewJob != nil && !previewIsCurrent {
                        Text("Options changed, preview again.").font(.caption).foregroundStyle(.orange)
                    }
                    Button("Publish OTA…", systemImage: "arrow.up.circle.fill") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .tint(forceRuntime ? .red : nil)
                        .disabled(!canRun)
                }
            }

            if let job = previewJob {
                Section {
                    LogView(job: job).frame(minHeight: 240)
                } header: {
                    HStack {
                        JobStatusIcon(status: job.status)
                        Text("Preview")
                        Spacer()
                        Button("Open in Jobs") { model.showJob(job) }.buttonStyle(.link)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Publish OTA to \(channel)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Publish", role: forceRuntime ? .destructive : nil) { run() }
        } message: {
            Text("\(useCurrent && !forceRuntime ? "Current main" : targets.sorted().joined(separator: ", ")) · \(platform) · \(Int(rollout))%\(critical ? " · CRITICAL" : "")\(forceRuntime ? " · FORCE RUNTIME" : "")")
        }
    }

    private func preview() {
        previewArgs = args
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .preview, title: "OTA preview (\(channel))",
                                         script: "scripts/ota.sh", args: args + ["--dry-run"], extraEnv: extraEnv))
        previewJobID = job.id
    }

    private func run() {
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .ota, title: "OTA \(channel): \(message.prefix(40))",
                                         script: "scripts/ota.sh", args: args + ["--yes"], extraEnv: extraEnv))
        model.showJob(job)
    }
}
