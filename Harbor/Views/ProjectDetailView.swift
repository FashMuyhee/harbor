import AppKit
import SwiftUI

/// The sections of an app's page.
enum ProjectTab: String, CaseIterable, Identifiable {
    case status = "Status", release = "Release", ota = "OTA Updates", settings = "Settings"
    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .status: "gauge.with.dots.needle.67percent"
        case .release: "shippingbox"
        case .ota: "bolt"
        case .settings: "slider.horizontal.3"
        }
    }

    var help: String {
        switch self {
        case .status: "What's live where: stores, OTA channels, git, builds and recent jobs"
        case .release: "Build a new version on this Mac and upload it to the stores"
        case .ota: "Publish a JavaScript update over the air, or hotfix an older release"
        case .settings: "App details, store keys and the release scripts in the repo"
        }
    }
}

struct ProjectDetailView: View {
    @Environment(AppModel.self) private var model
    let project: Project

    private var tab: ProjectTab { model.projectTabs[project.id] ?? .status }

    var body: some View {
        VStack(spacing: 0) {
            ProjectHeader(project: project, tab: Binding(get: { tab }, set: { model.projectTabs[project.id] = $0 }))
            Divider()
            Group {
                switch tab {
                case .status: StatusTab(project: project)
                case .release: ReleaseTab(project: project)
                case .ota: OTATab(project: project, draft: model.otaDraft(for: project.id))
                case .settings: ProjectSettingsTab(project: project)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(project.name)
        .toolbar {
            ToolbarItem {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh(project) } }
                    .disabled(model.isRefreshing(project.id))
                    .help("Refresh this app's status and store data")
            }
        }
    }
}

struct ProjectHeader: View {
    @Environment(AppModel.self) private var model
    let project: Project
    @Binding var tab: ProjectTab
    @State private var promoting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                ProjectIconView(project: project, size: 60)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(project.name).font(.geist(.title))
                        if model.isRefreshing(project.id) {
                            ProgressView().controlSize(.small).help("Refreshing status and store data")
                        }
                    }
                    HStack(spacing: 8) {
                        PlatformBadges(ios: project.supportsIOS, android: project.supportsAndroid)
                        if !project.iosBundleID.isEmpty {
                            CopyableText(text: project.iosBundleID, label: "Bundle ID copied")
                        }
                        Text("·").foregroundStyle(.tertiary)
                        CopyableText(text: project.displayPath, label: "Path copied")
                    }
                }
                Spacer()
                HStack(spacing: 8) {
                    BranchMenu(project: project)
                    if project.hasScript("promote.sh") {
                        Button { promoting = true } label: {
                            Label("Promote dev → main", systemImage: "arrow.triangle.merge")
                                .font(.geist(.callout, .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .help("Move what's been tested on dev to main, ready for an OTA. Shows a dry run first.")
                    }
                    IconButton("Show in Finder", systemImage: "folder", help: "Show the repo in Finder") {
                        NSWorkspace.shared.open(project.repoURL)
                    }
                    IconButton("Open in Terminal", systemImage: "apple.terminal", help: "Open the repo in Terminal") {
                        if let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                            NSWorkspace.shared.open([project.repoURL], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
                        }
                    }
                }
            }
            TabStrip(selection: $tab)
        }
        .padding(.horizontal, 28)
        .padding(.top, 20)
        .padding(.bottom, 12)
        .sheet(isPresented: $promoting) { PromoteSheet(project: project) }
    }
}

/// Icon + label tabs under the header. Each tab's tooltip says what's in it.
struct TabStrip: View {
    @Binding var selection: ProjectTab
    @Namespace private var underline
    @State private var hovered: ProjectTab?

    var body: some View {
        HStack(spacing: 4) {
            ForEach(ProjectTab.allCases) { tab in
                let selected = tab == selection
                Button { withAnimation(.smooth(duration: 0.25)) { selection = tab } } label: {
                    Label(tab.rawValue, systemImage: tab.systemImage)
                        .font(.geist(.callout, selected ? .semibold : .medium))
                        .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(.tint.opacity(0.14))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.tint.opacity(0.3), lineWidth: 0.5))
                                    .matchedGeometryEffect(id: "tab", in: underline)
                            } else if hovered == tab {
                                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.quaternary.opacity(0.6))
                            }
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? tab : (hovered == tab ? nil : hovered) }
                .help(tab.help)
                .keyboardShortcut(KeyEquivalent(Character("\(ProjectTab.allCases.firstIndex(of: tab)! + 1)")), modifiers: .command)
            }
            Spacer()
        }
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
                    Notice(.danger, "Couldn't read this app's status", message: error) {
                        Button("Try Again", systemImage: "arrow.clockwise") { Task { await model.refresh(project) } }
                            .controlSize(.small)
                            .padding(.top, 4)
                            .help("Run scripts/status.sh again")
                    }
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12)], spacing: 12) {
                    VersionTile(title: "On this Mac", value: report?.local.version ?? "—",
                                detail: "iOS \(report?.local.iosBuildNumber ?? "?") · Android \(report?.local.androidVersionCode.map(String.init) ?? "?")",
                                systemImage: "laptopcomputer")
                        .help("The version in app.version.json, with the next build numbers")
                    if project.supportsIOS {
                        let t = store.iosTile
                        VersionTile(title: "App Store", value: t.value, detail: t.detail, health: t.health, systemImage: "apple.logo")
                    }
                    if project.supportsAndroid {
                        let t = store.playTile
                        VersionTile(title: "Google Play", value: t.value, detail: t.detail, health: t.health, systemImage: "smartphone")
                    }
                    let ota = report?.lastOTA
                    VersionTile(title: "Last OTA", value: ota.map { $0.label ?? $0.runtimeVersion } ?? "—",
                                detail: ota.map { "\($0.branch) · \($0.ageText)" } ?? "No updates yet",
                                health: ota == nil ? .idle : .live, systemImage: "bolt.fill")
                }

                if report == nil && model.status.loading.contains(project.id) {
                    LoadingView("Reading the repo and EAS…", detail: "scripts/status.sh")
                        .surface(radius: Radius.medium, padding: 14)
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
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
        }
    }

    private func storesCard(_ store: StoreSnapshot) -> some View {
        Card("Stores", systemImage: "storefront", subtitle: "Live and pending versions, from the store APIs") {
            if project.supportsIOS {
                InfoRow(title: "App Store") {
                    VStack(alignment: .trailing, spacing: 2) {
                        if let ios = store.ios {
                            Text(ios.live.map { "\($0.versionString) · \(Fmt.state($0.state))" } ?? "Not on sale")
                            if let pending = ios.pending {
                                Text("\(pending.versionString) · \(Fmt.state(pending.state))").font(.geist(.caption)).foregroundStyle(Tone.warning.color)
                            }
                        }
                        if let error = store.iosError { errorText(error) }
                    }
                }
                if let builds = store.ios?.builds, !builds.isEmpty {
                    InfoRow(title: "TestFlight") {
                        VStack(alignment: .trailing, spacing: 2) {
                            ForEach(builds.prefix(3)) { b in
                                Text("\(b.version ?? "?") (\(b.buildNumber)) · \(Fmt.state(b.processingState)) · \(Fmt.relative(Fmt.date(b.uploadedDate)))")
                                    .font(.geist(.caption))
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
                                .font(.geist(track.track == "production" ? .callout : .caption))
                        }
                        if let play = store.play, play.allSatisfy({ $0.live == nil }) {
                            Text("No releases").foregroundStyle(.secondary)
                        }
                        if let error = store.playError { errorText(error) }
                    }
                }
            }
            InfoRow("Fetched", Fmt.relative(store.fetchedAt)).foregroundStyle(.tertiary)
        }
    }

    /// Missing setup ("Add …", "Set …") is a next step, not a failure.
    @ViewBuilder
    private func errorText(_ error: String) -> some View {
        let setup = error.hasPrefix("Add ") || error.hasPrefix("Set ")
        HStack(spacing: 4) {
            Image(systemName: setup ? "key.horizontal" : "xmark.octagon.fill")
            Text(error)
        }
        .font(.geist(.caption))
        .foregroundStyle(setup ? AnyShapeStyle(.secondary) : AnyShapeStyle(Tone.danger.color))
        if setup {
            Button("Open Settings") { model.projectTabs[project.id] = .settings }
                .buttonStyle(.link).font(.geist(.caption, .semibold))
                .help("Add the store key in this app's Settings tab")
        }
    }

    private func gitCard(_ report: StatusReport) -> some View {
        Card("Repository", systemImage: "arrow.triangle.branch", subtitle: "The checkout on this Mac") {
            InfoRow(title: "Branch") { Chip(text: report.git.branch, systemImage: "arrow.triangle.branch", tone: .accent, mono: true) }
            InfoRow(title: "HEAD") { Text(Fmt.shortSHA(report.git.head)).font(.code(.callout)) }
            InfoRow(title: "Working tree") {
                Label(report.git.dirty ? "Uncommitted changes" : "Clean",
                      systemImage: report.git.dirty ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(report.git.dirty ? Tone.warning.color : Tone.success.color)
                    .help(report.git.dirty ? "Releases need a clean tree: commit or stash first" : "Nothing uncommitted")
            }
            InfoRow("Status fetched", Fmt.relative(project.statusFetchedAt))
        }
    }

    private func releasesCard(_ report: StatusReport) -> some View {
        Card("Releases", systemImage: "tag", subtitle: "Store versions tagged in git") {
            let versions = report.git.releasedVersions
            if versions.isEmpty {
                Text("No releases yet. Each release tags vX.Y.Z; a release/X.Y.Z branch only appears if a hotfix is cherry-picked onto it.")
                    .font(.geist(.callout)).foregroundStyle(.secondary)
            }
            ForEach(versions.prefix(5), id: \.self) { v in
                let tag = report.git.tags.first { $0.version == v }
                let branch = report.git.releaseBranches.first { $0.version == v }
                InfoRow(title: "v\(v)") {
                    HStack(spacing: 6) {
                        Text(tag.map { "tagged " + Fmt.relative(Fmt.date($0.date)) } ?? "no tag").foregroundStyle(.secondary)
                        if branch != nil { Chip(text: "hotfix branch", systemImage: "bandage", tone: .warning) }
                    }
                }
            }
        }
    }

    private func buildsCard(_ report: StatusReport) -> some View {
        Card("EAS builds", systemImage: "cloud", subtitle: "Recent builds on your Expo account") {
            if let error = report.eas?.builds.errorMessage {
                Notice(.danger, "Couldn't load EAS builds", message: error)
            }
            if report.builds.isEmpty && report.eas?.builds.errorMessage == nil {
                Text("No EAS builds yet.").font(.geist(.callout)).foregroundStyle(.secondary)
            }
            ForEach(report.builds.prefix(5)) { b in
                HStack(spacing: 10) {
                    Image(systemName: b.platform == "ios" ? "apple.logo" : "smartphone")
                        .frame(width: 16).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(b.appVersion ?? "?") (\(b.buildNumber ?? "?"))").monospacedDigit()
                        Text("\(b.profile ?? "—") · \(b.channel ?? "—")").font(.geist(.caption)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 1) {
                        HStack(spacing: 5) {
                            StatusDot(health: b.status == "FINISHED" ? .live : b.status == "ERRORED" ? .problem : .pending)
                            Text(Fmt.state(b.status))
                                .foregroundStyle(b.status == "ERRORED" ? AnyShapeStyle(Tone.danger.color) : AnyShapeStyle(.primary))
                        }
                        Text(Fmt.relative(Fmt.date(b.createdAt))).font(.geist(.caption)).foregroundStyle(.secondary)
                    }
                }
                .font(.geist(.callout))
            }
        }
    }

    private func updatesCard(_ report: StatusReport) -> some View {
        let names = report.channels.map(\.channel)
        // Preview and production first, in that order, then any other channel.
        let options = ["preview", "production"].filter(names.contains) + names.filter { $0 != "preview" && $0 != "production" }
        let selected: String? = options.contains(otaChannel) ? otaChannel : options.contains("production") ? "production" : options.first
        let channel = report.channels.first { $0.channel == selected }
        return Card("OTA updates", systemImage: "bolt", subtitle: "Published over the air, by runtime", tone: .warning) {
            if options.count > 1 {
                Picker("Channel", selection: Binding(get: { selected ?? "" }, set: { otaChannel = $0 })) {
                    ForEach(options, id: \.self) { Text($0.capitalized).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Which OTA channel to show")
            }
        } content: {
            if let error = report.eas?.updates.errorMessage {
                Notice(.danger, "Couldn't load OTA updates", message: error)
            }
            if let channel {
                ForEach(channel.runtimes) { runtime in
                    VStack(alignment: .leading, spacing: 6) {
                        Chip(text: "runtime \(runtime.runtimeVersion)", systemImage: "cpu", mono: true)
                        ForEach(runtime.updates.prefix(4)) { u in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(u.title).lineLimit(1)
                                Spacer()
                                Text(u.platforms.joined(separator: " + ")).font(.geist(.caption)).foregroundStyle(.secondary)
                                Text(u.ageText).font(.geist(.caption)).foregroundStyle(.tertiary)
                            }
                            .font(.geist(.callout))
                        }
                    }
                }
            } else if report.eas?.updates.errorMessage == nil {
                Text("No updates yet.").font(.geist(.callout)).foregroundStyle(.secondary)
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
    /// HEAD when the preview ran: switching branch (or pulling) afterwards needs a new preview.
    @State private var previewHead: String?
    @State private var confirming = false

    /// What the user clicked while on the wrong branch, held until they switch or cancel.
    enum GuardedAction { case preview, run }
    @State private var branches: GitBranches?
    @State private var wrongBranchAction: GuardedAction?
    @State private var switchingBranch = false

    private var local: LocalVersionFile? { LocalVersionFile.read(repoPath: project.repoPath) }

    /// release.sh refuses to run anywhere else (scripts/harbor.env, default main).
    private var baseBranch: String { RepoScripts.baseBranch(repoPath: project.repoPath) }
    private var currentBranchName: String {
        guard let branches else { return "?" }
        return branches.current ?? "detached HEAD at \(branches.headSHA)"
    }
    private var onWrongBranch: Bool { branches.map { $0.current != baseBranch } ?? false }
    private var branchSwitchBlocker: String? {
        if model.jobs.hasActiveJob(for: project.id, kinds: [.build, .ota, .preview, .store]) {
            return "A job is running for \(project.name). Switch when it finishes."
        }
        return branches?.switchBlocker(to: baseBranch)
    }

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
    private var previewIsCurrent: Bool {
        previewJob != nil && previewArgs == args && (branches == nil || previewHead == branches?.headSHA)
    }
    private var canRun: Bool {
        previewIsCurrent && previewJob?.status == .succeeded && previewJob?.releaseResult?.ok == true
            && !model.jobs.hasActiveJob(for: project.id, kinds: [.build]) && !onWrongBranch
    }

    var body: some View {
        if !project.hasScript("release.sh") {
            MissingScriptView(project: project, script: "release.sh", systemImage: "shippingbox",
                              purpose: "Releases run scripts/release.sh in the repo.")
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            Section {
                FlowStepper(steps: steps)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            if onWrongBranch {
                Section {
                    Notice(.warning, "You're on \(currentBranchName). Releases are built from \(baseBranch).",
                           message: branchSwitchBlocker ?? "release.sh only builds from \(baseBranch). Switch the checkout before you preview or run.",
                           systemImage: "arrow.triangle.branch") {
                        Button(switchingBranch ? "Switching…" : "Switch to \(baseBranch)", systemImage: "arrow.triangle.swap") {
                            switchToBase(then: nil)
                        }
                        .disabled(branchSwitchBlocker != nil || switchingBranch)
                    }
                }
            }

            Section {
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
                        Notice(.warning, "\(local.version) was bumped but never released",
                               message: "\"\(local.version) as is\" ships it without another bump.")
                    }
                }
            } header: {
                FormHeader(title: "Version", systemImage: "number", subtitle: "What the new release is called")
            }

            Section {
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
                Label(summary, systemImage: "text.alignleft").font(.geist(.caption)).foregroundStyle(.secondary)
            } header: {
                FormHeader(title: "Build & upload", systemImage: "hammer", subtitle: "Built on this Mac with eas build --local")
            }

            Section {
                HStack {
                    IconButton("Reset", systemImage: "arrow.counterclockwise", help: "Back to the default options and clear the preview") { resetForm() }
                    Button("Preview (dry run)", systemImage: "eye") { guarded(.preview) }
                        .controlSize(.large)
                        .help("Check the tree, branch, toolchain and keys without changing anything")
                    Spacer()
                    if previewJob != nil && !previewIsCurrent {
                        Label("Options changed, preview again", systemImage: "arrow.triangle.2.circlepath")
                            .font(.geist(.caption, .medium)).foregroundStyle(Tone.warning.color)
                    }
                    Button("Run Release…", systemImage: "paperplane.fill") { guarded(.run) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!canRun)
                        .opacity(canRun ? 1 : 0.45)
                        .help(canRun ? "Bump, tag, build and upload \(targetVersion ?? "")" : "Run a passing preview with these exact options first")
                }
            } header: {
                FormHeader(title: "Preview, then run", systemImage: "checkmark.shield", subtitle: "Nothing changes until you confirm", tone: .success)
            } footer: {
                Text("The dry run checks the tree, branch, toolchain and keys, and prints every command. Run is enabled once it passes with these exact options. A release only tags vX.Y.Z; a release branch is made later, only if a hotfix needs one.")
            }

            if let job = previewJob {
                Section {
                    PreviewResultView(job: job)
                    LogView(job: job).frame(minHeight: 240)
                } header: {
                    HStack {
                        FormHeader(title: "Preview result", systemImage: "doc.text.magnifyingglass", subtitle: "Every command the release would run")
                        Spacer()
                        IconButton("Open in Jobs", systemImage: "arrow.up.forward.square", help: "Open this preview in Jobs") { model.showJob(job) }
                        IconButton("Clear", systemImage: "xmark.circle", help: "Hide this preview (it stays in Jobs)") { previewJobID = nil; previewArgs = [] }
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
        .alert("Wrong branch: you're on \(currentBranchName)",
               isPresented: Binding(get: { wrongBranchAction != nil }, set: { if !$0 { wrongBranchAction = nil } }),
               presenting: wrongBranchAction) { action in
            if branchSwitchBlocker == nil {
                Button(action == .preview ? "Switch to \(baseBranch) and Preview" : "Switch to \(baseBranch)") {
                    switchToBase(then: action == .preview ? .preview : nil)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            let what = action == .preview ? "previewing" : "releasing"
            if let blocker = branchSwitchBlocker {
                Text("Releases are built from \(baseBranch), so Harbor stopped before \(what). \(blocker)")
            } else if action == .run {
                Text("Releases are built from \(baseBranch), so Harbor stopped before releasing. After switching, run the preview again: it has to pass on \(baseBranch).")
            } else {
                Text("Releases are built from \(baseBranch), so Harbor stopped before \(what). Nothing has run yet.")
            }
        }
        .readingBranches(of: project, model: model, into: $branches)
    }

    /// Checks the checked-out branch right before a preview or run (the user's
    /// terminal can switch it at any time). On the wrong branch nothing is
    /// queued: an alert offers to switch to the base branch instead.
    private func guarded(_ action: GuardedAction) {
        Task {
            if let fresh = try? await GitBranches.load(repoPath: project.repoPath) { branches = fresh }
            if onWrongBranch {
                wrongBranchAction = action
                return
            }
            switch action {
            case .preview: preview()
            case .run: if canRun { confirming = true }
            }
        }
    }

    private func switchToBase(then next: GuardedAction?) {
        guard let current = branches, branchSwitchBlocker == nil, !switchingBranch else { return }
        let base = baseBranch, repoPath = project.repoPath, ref = project.ref, name = project.name
        switchingBranch = true
        Task {
            defer { switchingBranch = false }
            do {
                try await current.switchTo(base, repoPath: repoPath)
                branches = try? await GitBranches.load(repoPath: repoPath)
                model.toasts.show(.success, "Switched to \(base)", message: name)
                if next == .preview, !onWrongBranch { preview() }
                await model.status.refresh(ref)
            } catch {
                model.toasts.show(.danger, "Couldn't switch to \(base)", message: error.localizedDescription)
                branches = try? await GitBranches.load(repoPath: repoPath)
            }
        }
    }

    private var steps: [FlowStep] {
        let configured = targetVersion != nil
        let previewState: StepState
        let previewDetail: String
        if let job = previewJob {
            if !previewIsCurrent {
                (previewState, previewDetail) = (.warning, "Options changed since the last preview")
            } else if job.status.isActive {
                (previewState, previewDetail) = (.running, "Checking the tree, toolchain and keys…")
            } else if job.status == .succeeded && job.releaseResult?.ok == true {
                (previewState, previewDetail) = (.done, "Preflight passed")
            } else {
                (previewState, previewDetail) = (.failed, job.releaseResult?.error ?? job.failure ?? "Preflight failed")
            }
        } else {
            (previewState, previewDetail) = (configured ? .current : .upcoming, "A dry run checks everything first")
        }
        let building = model.jobs.hasActiveJob(for: project.id, kinds: [.build])
        return [
            FlowStep(title: "Choose", detail: configured ? "\(local?.version ?? "?") → \(targetVersion ?? "?") · \(platformName)" : "Pick a version",
                     systemImage: "slider.horizontal.3", state: configured ? .done : .current),
            FlowStep(title: "Preview", detail: previewDetail, systemImage: "eye", state: previewState),
            FlowStep(title: "Release", detail: building ? "A build is running" : canRun ? "Ready: confirm to start" : "Unlocks after a passing preview",
                     systemImage: "paperplane", state: building ? .running : canRun ? .current : .upcoming),
        ]
    }

    private var platformName: String { platform == "all" ? "iOS + Android" : platform == "ios" ? "iOS" : "Android" }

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
        previewHead = nil
    }

    private func preview() {
        previewArgs = args
        previewHead = branches?.headSHA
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
            LoadingView("Running preflight…")
        default:
            if let result = job.releaseResult {
                if result.ok {
                    Notice(.success, "Preflight passed: \(result.previousVersion ?? "?") → \(result.version ?? "?")",
                           message: "Run Release is unlocked for these exact options.", systemImage: "checkmark.seal.fill")
                } else {
                    Notice(.danger, result.error ?? "Preflight failed",
                           message: (result.preflightProblems ?? []).map { "• \($0)" }.joined(separator: "\n"))
                }
            } else {
                Notice(.danger, "No result from the script", message: job.failure ?? job.status.rawValue.capitalized)
            }
        }
    }
}

/// Shown in place of a tab when the repo is missing the script it runs.
struct MissingScriptView: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let script: String
    let systemImage: String
    let purpose: String

    var body: some View {
        ContentUnavailableView {
            Label("scripts/\(script) isn't in this repo", systemImage: systemImage)
        } description: {
            Text("\(purpose) Harbor can write its release scripts into the repo for you.")
        } actions: {
            Button("Set Up Scripts in Settings", systemImage: "wand.and.stars") { model.projectTabs[project.id] = .settings }
                .buttonStyle(.borderedProminent)
                .help("Open Settings → Release scripts to add the missing files")
        }
    }
}
