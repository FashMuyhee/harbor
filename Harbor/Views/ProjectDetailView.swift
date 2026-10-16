import AppKit
import SwiftUI

struct ProjectDetailView: View {
    @Environment(AppModel.self) private var model
    let project: Project

    enum Tab: String, CaseIterable, Identifiable {
        case status = "Status", release = "Release", ota = "OTA", settings = "Settings"
        var id: String { rawValue }
        var systemImage: String {
            switch self {
            case .status: "gauge.with.dots.needle.33percent"
            case .release: "shippingbox"
            case .ota: "bolt"
            case .settings: "gearshape"
            }
        }
    }

    @State private var tab: Tab = .status

    var body: some View {
        VStack(spacing: 0) {
            ProjectHeader(project: project)
            Divider()
            Group {
                switch tab {
                case .status: StatusTab(project: project)
                case .release: ReleaseTab(project: project)
                case .ota: OTATab(project: project)
                case .settings: ProjectSettingsTab(project: project)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(project.name)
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
                    .help("Refresh status and store data")
            }
        }
    }
}

struct ProjectHeader: View {
    @Environment(AppModel.self) private var model
    let project: Project
    @State private var promoting = false

    var body: some View {
        HStack(spacing: 16) {
            ProjectIconView(project: project, size: 64)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(project.name).font(.title.weight(.bold))
                    if model.isRefreshing(project.id) { ProgressView().controlSize(.small) }
                }
                HStack(spacing: 8) {
                    PlatformBadges(ios: project.supportsIOS, android: project.supportsAndroid)
                    if !project.iosBundleID.isEmpty {
                        Text(project.iosBundleID).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Text(project.displayPath).font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            if project.hasScript("promote.sh") {
                Button("Promote dev → main", systemImage: "arrow.up.forward.circle") { promoting = true }
                    .buttonStyle(.bordered)
                    .help("Move what's been tested on dev to main, ready for an OTA")
            }
            Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.open(project.repoURL) }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .help("Show the repo in Finder")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .sheet(isPresented: $promoting) { PromoteSheet(project: project) }
    }
}

// MARK: - Status

struct StatusTab: View {
    @Environment(AppModel.self) private var model
    let project: Project
    /// The OTA card's channel; production by default.
    @State private var otaChannel = "production"

    var body: some View {
        let report = model.status.reports[project.id]
        let store = model.store.snapshots[project.id] ?? StoreSnapshot()
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let error = model.status.errors[project.id] {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.1), in: .rect(cornerRadius: 10))
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)], spacing: 12) {
                    VersionTile(title: "Local", value: report?.local.version ?? "—",
                                detail: "iOS \(report?.local.iosBuildNumber ?? "?") · Android \(report?.local.androidVersionCode.map(String.init) ?? "?")")
                    if project.supportsIOS {
                        let t = store.iosTile
                        VersionTile(title: "App Store", value: t.value, detail: t.detail, health: t.health)
                    }
                    if project.supportsAndroid {
                        let t = store.playTile
                        VersionTile(title: "Google Play", value: t.value, detail: t.detail, health: t.health)
                    }
                    let ota = report?.lastOTA
                    VersionTile(title: "Last OTA", value: ota.map { $0.label ?? $0.runtimeVersion } ?? "—",
                                detail: ota.map { "\($0.branch) · \($0.ageText)" } ?? "No updates yet", health: ota == nil ? .idle : .live)
                }

                HStack(alignment: .top, spacing: 18) {
                    VStack(spacing: 18) {
                        storesCard(store)
                        if let report { releasesCard(report) }
                        LocalBuildsCard(project: project)
                        if let report { updatesCard(report) }
                    }
                    VStack(spacing: 18) {
                        ProjectJobsCard(project: project)
                        if let report {
                            gitCard(report)
                            buildsCard(report)
                        }
                    }
                }

                if report == nil && model.status.loading.contains(project.id) {
                    ProgressView("Running status.sh…").frame(maxWidth: .infinity)
                }
            }
            .padding(24)
        }
    }

    private func storesCard(_ store: StoreSnapshot) -> some View {
        Card("Stores", systemImage: "storefront") {
            if project.supportsIOS {
                InfoRow(title: "App Store") {
                    VStack(alignment: .trailing, spacing: 2) {
                        if let ios = store.ios {
                            Text(ios.live.map { "\($0.versionString) · \(Fmt.state($0.state))" } ?? "Not on sale")
                            if let pending = ios.pending {
                                Text("\(pending.versionString) · \(Fmt.state(pending.state))").font(.caption).foregroundStyle(.orange)
                            }
                        }
                        if let error = store.iosError { Text(error).font(.caption).foregroundStyle(.orange) }
                    }
                }
                if let builds = store.ios?.builds, !builds.isEmpty {
                    InfoRow(title: "TestFlight") {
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
                InfoRow(title: "Google Play") {
                    VStack(alignment: .trailing, spacing: 2) {
                        ForEach((store.play ?? []).filter { $0.live != nil }) { track in
                            Text("\(track.track): \(track.live?.summary ?? "—")")
                                .font(track.track == "production" ? .callout : .caption)
                        }
                        if let play = store.play, play.allSatisfy({ $0.live == nil }) {
                            Text("No releases").foregroundStyle(.secondary)
                        }
                        if let error = store.playError { Text(error).font(.caption).foregroundStyle(.orange) }
                    }
                }
            }
            InfoRow("Fetched", Fmt.relative(store.fetchedAt)).foregroundStyle(.tertiary)
        }
    }

    private func gitCard(_ report: StatusReport) -> some View {
        Card("Repository", systemImage: "arrow.triangle.branch") {
            InfoRow("Branch", report.git.branch)
            InfoRow("HEAD", Fmt.shortSHA(report.git.head))
            InfoRow(title: "Working tree") {
                Label(report.git.dirty ? "Uncommitted changes" : "Clean",
                      systemImage: report.git.dirty ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(report.git.dirty ? .orange : .green)
            }
            InfoRow("Status fetched", Fmt.relative(project.statusFetchedAt))
        }
    }

    private func releasesCard(_ report: StatusReport) -> some View {
        Card("Releases", systemImage: "tag") {
            let versions = report.git.releasedVersions
            if versions.isEmpty {
                Text("No releases yet. Each release tags vX.Y.Z; a release/X.Y.Z branch only appears if a hotfix is cherry-picked onto it.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(versions.prefix(5), id: \.self) { v in
                let tag = report.git.tags.first { $0.version == v }
                let branch = report.git.releaseBranches.first { $0.version == v }
                InfoRow(title: "v\(v)") {
                    Text([tag.map { "tagged " + Fmt.relative(Fmt.date($0.date)) } ?? "no tag",
                          branch.map { _ in "hotfix branch" }].compactMap(\.self).joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func buildsCard(_ report: StatusReport) -> some View {
        Card("EAS builds", systemImage: "cloud") {
            if let error = report.eas?.builds.errorMessage {
                Text(error).foregroundStyle(.orange).font(.caption)
            }
            ForEach(report.builds.prefix(5)) { b in
                HStack(spacing: 10) {
                    Image(systemName: b.platform == "ios" ? "apple.logo" : "smartphone")
                        .frame(width: 16).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(b.appVersion ?? "?") (\(b.buildNumber ?? "?"))").monospacedDigit()
                        Text("\(b.profile ?? "—") · \(b.channel ?? "—")").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 1) {
                        HStack(spacing: 5) {
                            StatusDot(health: b.status == "FINISHED" ? .live : b.status == "ERRORED" ? .problem : .pending)
                            Text(Fmt.state(b.status))
                        }
                        Text(Fmt.relative(Fmt.date(b.createdAt))).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
            }
        }
    }

    private func updatesCard(_ report: StatusReport) -> some View {
        let names = report.channels.map(\.channel)
        // Preview and production first, in that order, then any other channel.
        let options = ["preview", "production"].filter(names.contains) + names.filter { $0 != "preview" && $0 != "production" }
        let selected: String? = options.contains(otaChannel) ? otaChannel : options.contains("production") ? "production" : options.first
        let channel = report.channels.first { $0.channel == selected }
        return Card("OTA updates", systemImage: "bolt") {
            if options.count > 1 {
                Picker("Channel", selection: Binding(get: { selected ?? "" }, set: { otaChannel = $0 })) {
                    ForEach(options, id: \.self) { Text($0.capitalized).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        } content: {
            if let error = report.eas?.updates.errorMessage {
                Text(error).foregroundStyle(.orange).font(.caption)
            }
            if let channel {
                ForEach(channel.runtimes) { runtime in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Runtime \(runtime.runtimeVersion)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(runtime.updates.prefix(4)) { u in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(u.title).lineLimit(1)
                                Spacer()
                                Text(u.platforms.joined(separator: " + ")).font(.caption).foregroundStyle(.secondary)
                                Text(u.ageText).font(.caption).foregroundStyle(.tertiary)
                            }
                            .font(.callout)
                        }
                    }
                }
            } else if report.eas?.updates.errorMessage == nil {
                Text("No updates yet.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Release

struct ReleaseTab: View {
    @Environment(AppModel.self) private var model
    let project: Project

    enum VersionChoice: Hashable { case asIs, bump(SemVer.Part), exact }

    /// nil until the user picks: then it follows `defaultChoice`.
    @State private var pickedChoice: VersionChoice?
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

    /// The version in app.version.json was bumped but never released (no tag
    /// v<version>, and above every release), so it can ship as is.
    private var localIsUnreleased: Bool {
        guard let local, let v = SemVer(local.version), let git = model.status.reports[project.id]?.git else { return false }
        return !git.isReleased(local.version) && git.releasedVersions.compactMap(SemVer.init).allSatisfy { $0 < v }
    }

    private var defaultChoice: VersionChoice { localIsUnreleased ? .asIs : .bump(.patch) }
    private var versionChoice: VersionChoice {
        let choice = pickedChoice ?? defaultChoice
        return choice == .asIs && !localIsUnreleased ? .bump(.patch) : choice
    }

    private var targetVersion: String? {
        switch versionChoice {
        case .asIs: local?.version
        case .bump(let part): local.flatMap { SemVer($0.version) }?.bumped(part).description
        case .exact: SemVer(exactVersion)?.description
        }
    }

    private var args: [String] {
        var a: [String]
        switch versionChoice {
        case .asIs: a = ["--bump", "none"]
        case .bump(let part): a = ["--bump", part.rawValue]
        case .exact: a = ["--version", exactVersion.trimmingCharacters(in: .whitespaces)]
        }
        // Harbor uploads to the stores itself once the build succeeds.
        a += ["--platform", platform, "--no-submit"]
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
                Picker("Version", selection: Binding(get: { versionChoice }, set: { pickedChoice = $0 })) {
                    if localIsUnreleased, let local { Text("\(local.version) as is").tag(VersionChoice.asIs) }
                    ForEach(SemVer.Part.allCases) { Text($0.rawValue.capitalized).tag(VersionChoice.bump($0)) }
                    Text("Exact").tag(VersionChoice.exact)
                }
                .pickerStyle(.segmented)
                if versionChoice == .exact {
                    TextField("Version", text: $exactVersion, prompt: Text("X.Y.Z"))
                }
                if let local {
                    LabeledContent("Result") {
                        if versionChoice == .asIs {
                            Text("\(local.version), no bump   ·   iOS \(local.iosBuildNumber)   ·   Android \(local.androidVersionCode)")
                                .monospacedDigit()
                        } else {
                            Text("\(local.version) → \(targetVersion ?? "?")   ·   iOS \(local.iosBuildNumber) → \((Int(local.iosBuildNumber) ?? 0) + 1)   ·   Android \(local.androidVersionCode) → \(local.androidVersionCode + 1)")
                                .monospacedDigit()
                        }
                    }
                    if localIsUnreleased && versionChoice != .asIs {
                        Text("\(local.version) was bumped but never released. \"\(local.version) as is\" ships it without another bump.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }

            Section("Build & submit") {
                Picker("Platforms", selection: $platform) {
                    Text("iOS + Android").tag("all")
                    Text("iOS").tag("ios")
                    Text("Android").tag("android")
                }
                Toggle("Upload to the stores (from Harbor)", isOn: $submit)
                Picker("Play track", selection: $track) {
                    Text("Internal testing").tag("internal")
                    Text("Production").tag("production")
                }
                .disabled(!submit)
                Toggle("Push to origin (main and the version tag)", isOn: $push)
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Button("Reset", systemImage: "arrow.counterclockwise") { resetForm() }
                        .help("Back to the default options and clear the preview")
                    Button("Preview (dry run)", systemImage: "eye") { preview() }
                    Spacer()
                    if previewJob != nil && !previewIsCurrent {
                        Text("Options changed, preview again.").font(.caption).foregroundStyle(.orange)
                    }
                    Button("Run Release…", systemImage: "hammer.fill") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canRun)
                        .opacity(canRun ? 1 : 0.45)
                }
            } footer: {
                Text("The dry run checks the tree, branch, toolchain and keys, and prints every command. Run is enabled once it passes with these exact options. A release only tags vX.Y.Z; a release branch is made later, only if a hotfix needs one.")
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
                        Button("Clear") { previewJobID = nil; previewArgs = [] }.buttonStyle(.link)
                    }
                }
            }

            SubmitExistingSection(project: project)

            PromoteToProductionSection(project: project)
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
        var s = versionChoice == .asIs ? "Tags v\(v) (no bump)" : "Commits the bump and tags v\(v)"
        s += push ? ", pushes to origin, " : " locally (no push), "
        s += "then builds \(platform == "all" ? "iOS and Android" : platform) on this Mac with eas build --local."
        if submit {
            let stores = [platform != "android" ? "TestFlight" : nil,
                          platform != "ios" ? "Play \(track == "internal" ? "internal testing" : "PRODUCTION")" : nil]
                .compactMap(\.self).joined(separator: " and ")
            s += " Then Harbor uploads to \(stores)."
        }
        return s
    }

    private func resetForm() {
        pickedChoice = nil
        exactVersion = ""
        platform = "all"
        submit = true
        track = "internal"
        push = true
        previewJobID = nil
        previewArgs = []
    }

    private func preview() {
        previewArgs = args
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .preview, title: "Release preview \(targetVersion ?? "")",
                                         script: "scripts/release.sh", args: args + ["--dry-run"]))
        previewJobID = job.id
    }

    private func run() {
        // Harbor asked for confirmation itself, so the script gets --yes.
        let job = Job(project: project.ref, kind: .build, title: "Release \(targetVersion ?? "")",
                      script: "scripts/release.sh", args: args + ["--yes"])
        if submit {
            let track = track
            job.onSuccess = { [model] build in
                guard let r = build.releaseResult, r.ok, let version = r.version else { return }
                let built = r.artifacts ?? [:]
                let plan = StoreUpload.Plan(
                    version: version, ios: built["ios"].flatMap(\.self) != nil, android: built["android"].flatMap(\.self) != nil,
                    track: track, releaseNotes: "",
                    iosArtifact: built["ios"].flatMap(\.self).map { URL(fileURLWithPath: $0) },
                    androidArtifact: built["android"].flatMap(\.self).map { URL(fileURLWithPath: $0) },
                    expectedVersionCode: r.androidVersionCode)
                guard plan.ios || plan.android else { return }
                let upload = StoreUpload.enqueue(plan, project: build.project, jobs: model.jobs, commit: true,
                                                 title: "Upload \(version) (\(track))")
                model.showJob(upload)
            }
        }
        model.jobs.enqueue(job)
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
