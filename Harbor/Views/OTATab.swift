import SwiftUI

struct OTATab: View {
    @Environment(AppModel.self) private var model
    @AppStorage(ClaudeCLI.modelKey) private var claudeModel = ""
    let project: Project

    enum Source: Hashable { case main, hotfix }

    /// The form, preview and Claude review live in AppModel's OTADraft for this
    /// app, so opening a job in Jobs and coming back keeps them. These proxies
    /// keep the view code reading like plain state.
    @Bindable var draft: OTADraft
    @State private var confirming = false

    private var platform: String { get { draft.platform } nonmutating set { draft.platform = newValue } }
    private var channel: String { get { draft.channel } nonmutating set { draft.channel = newValue } }
    private var source: Source { get { draft.source } nonmutating set { draft.source = newValue } }
    private var targets: Set<String> { get { draft.targets } nonmutating set { draft.targets = newValue } }
    private var pickedCommits: Set<String> { get { draft.pickedCommits } nonmutating set { draft.pickedCommits = newValue } }
    private var message: String { get { draft.message } nonmutating set { draft.message = newValue } }
    private var critical: Bool { get { draft.critical } nonmutating set { draft.critical = newValue } }
    private var rollout: Double { get { draft.rollout } nonmutating set { draft.rollout = newValue } }
    private var cherryPicks: String { get { draft.cherryPicks } nonmutating set { draft.cherryPicks = newValue } }
    private var forceRuntime: Bool { get { draft.forceRuntime } nonmutating set { draft.forceRuntime = newValue } }
    private var forceConfirmation: String { get { draft.forceConfirmation } nonmutating set { draft.forceConfirmation = newValue } }
    private var skipFingerprint: Bool { get { draft.skipFingerprint } nonmutating set { draft.skipFingerprint = newValue } }
    private var showEscapeHatches: Bool { get { draft.showEscapeHatches } nonmutating set { draft.showEscapeHatches = newValue } }
    private var previewJobID: UUID? { get { draft.previewJobID } nonmutating set { draft.previewJobID = newValue } }
    private var previewArgs: [String] { get { draft.previewArgs } nonmutating set { draft.previewArgs = newValue } }
    private var context: OTAContext? { get { draft.context } nonmutating set { draft.context = newValue } }
    private var contextArgs: [String] { get { draft.contextArgs } nonmutating set { draft.contextArgs = newValue } }
    private var review: ClaudeReview? { get { draft.review } nonmutating set { draft.review = newValue } }
    private var aiTask: Task<Void, Never>? { get { draft.aiTask } nonmutating set { draft.aiTask = newValue } }
    private var aiActivity: String? { get { draft.aiActivity } nonmutating set { draft.aiActivity = newValue } }
    private var aiError: String? { get { draft.aiError } nonmutating set { draft.aiError = newValue } }

    private var versions: [String] {
        Array((model.status.reports[project.id]?.git.releasedVersions ?? []).prefix(4))
    }

    /// Main publishes origin/main to its own runtime; a hotfix (or force runtime)
    /// publishes to the selected released versions.
    private var useCurrent: Bool { source == .main && !forceRuntime }
    private var canCherryPick: Bool { source == .hotfix && !forceRuntime && !shipAllOfMain }

    /// The picked hotfix versions, as the key of main's native check against them.
    private var mainCheckKey: String { source == .hotfix && !forceRuntime ? targets.sorted().joined(separator: ",") : "" }
    private var mainCheck: NativeCheck? {
        !mainCheckKey.isEmpty && draft.mainNativeKey == mainCheckKey ? draft.mainNativeCheck : nil
    }
    /// Main has the same native code as every picked version's store build.
    private var mainCanShip: Bool { mainCheck.map { !$0.targets.isEmpty && $0.targets.allSatisfy(\.canShipOTA) } ?? false }
    /// Hotfix with all of main: verified, unlike the Force runtime escape hatch.
    private var shipAllOfMain: Bool { source == .hotfix && !forceRuntime && draft.shipAllOfMain && mainCanShip }

    /// Picked commits oldest first (the order they apply in), then typed ones.
    private var cherryPickSHAs: [String] {
        guard canCherryPick else { return [] }
        let picked = candidates.reversed().map(\.sha).filter(pickedCommits.contains)
        let typed = cherryPicks.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        return picked + typed.filter { t in !picked.contains { $0.hasPrefix(t) } }
    }

    /// Which builds and where from: shared by ota.sh and ota-context.sh.
    private var sourceArgs: [String] {
        var a: [String] = useCurrent ? ["--current"] : ["--targets", targets.sorted().joined(separator: ",")]
        a += ["--channel", channel]
        if !cherryPickSHAs.isEmpty { a += ["--cherry-pick", cherryPickSHAs.joined(separator: ",")] }
        // All of main to older versions is ota.sh's --force-runtime; its
        // fingerprint gate checks main against each version before publishing.
        if forceRuntime || shipAllOfMain { a.append("--force-runtime") }
        return a
    }

    // Hotfix candidates: commits on origin/main since the target's release tag.
    @State private var candidates: [CandidateCommit] = []
    @State private var candidatesBase: String?
    @State private var candidatesError: String?
    @State private var candidatesLoading = false

    private var args: [String] {
        var a = sourceArgs + ["--platform", platform, "--message", message.trimmingCharacters(in: .whitespacesAndNewlines)]
        if critical { a.append("--critical") }
        if rollout < 100 { a += ["--rollout", String(Int(rollout))] }
        if skipFingerprint { a.append("--skip-fingerprint") }
        return a
    }

    /// ota.sh asks for the version to be typed even with --yes; without a TTY it
    /// reads it from this variable instead.
    private var extraEnv: [String: String] {
        if forceRuntime { return ["OTA_FORCE_RUNTIME_CONFIRM": forceConfirmation.trimmingCharacters(in: .whitespaces)] }
        // Verified by the native check, so Harbor confirms the versions itself.
        if shipAllOfMain { return ["OTA_FORCE_RUNTIME_CONFIRM": targets.sorted().joined(separator: ",")] }
        return [:]
    }

    private var hasTargets: Bool { useCurrent || !targets.isEmpty }

    private var isValid: Bool {
        let forceOK = !forceRuntime || forceConfirmation.trimmingCharacters(in: .whitespaces) == targets.sorted().joined(separator: ",")
        return hasTargets && forceOK && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var previewJob: Job? { model.jobs.job(id: previewJobID) }
    private var previewIsCurrent: Bool { previewJob != nil && previewArgs == args }
    private var canRun: Bool { isValid && previewIsCurrent && previewJob?.status == .succeeded }
    private var steps: [FlowStep] {
        let configured = isValid
        let previewState: StepState
        let previewDetail: String
        if let job = previewJob {
            if !previewIsCurrent {
                (previewState, previewDetail) = (.warning, "Options changed since the last preview")
            } else if job.status.isActive {
                (previewState, previewDetail) = (.running, "Checking the native fingerprint…")
            } else if job.status == .succeeded {
                (previewState, previewDetail) = (.done, "Preview passed")
            } else if job.otaResult?.blockedCurrentRuntime != nil {
                (previewState, previewDetail) = (.failed, "Blocked: main has native changes")
            } else {
                (previewState, previewDetail) = (.failed, job.failure ?? "Preview failed")
            }
        } else {
            (previewState, previewDetail) = (configured ? .current : .upcoming, "A dry run checks everything first")
        }
        let publishing = model.jobs.hasActiveJob(for: project.id, kinds: [.ota])
        let source = useCurrent ? "main" : targets.isEmpty ? "pick a release"
            : (shipAllOfMain ? "all of main to " : "hotfix ") + targets.sorted().joined(separator: ", ")
        return [
            FlowStep(title: "Choose", detail: configured ? "\(source) → \(channel)" : !hasTargets ? "Pick a source" : "Write a message",
                     systemImage: "slider.horizontal.3", state: configured ? .done : .current),
            FlowStep(title: "Preview", detail: previewDetail, systemImage: "eye", state: previewState),
            FlowStep(title: "Publish", detail: publishing ? "An OTA is publishing" : canRun ? "Ready: confirm to publish" : "Unlocks after a passing preview",
                     systemImage: "bolt", state: publishing ? .running : canRun ? .current : .upcoming),
        ]
    }

    private var contextIsCurrent: Bool { context != nil && contextArgs == sourceArgs }

    var body: some View {
        if !project.hasScript("ota.sh") {
            MissingScriptView(project: project, script: "ota.sh", systemImage: "bolt.slash",
                              purpose: "OTA updates run scripts/ota.sh in the repo.")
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

            Section {
                Picker("Platforms", selection: $draft.platform) {
                    Text("iOS + Android").tag("all")
                    Text("iOS").tag("ios")
                    Text("Android").tag("android")
                }
                Picker("Channel", selection: $draft.channel) {
                    Text("preview").tag("preview")
                    Text("production").tag("production")
                }
                .pickerStyle(.segmented)
                .help("preview reaches internal testers; production reaches everyone on that version")
            } header: {
                FormHeader(title: "Where", systemImage: "scope", subtitle: "Which apps get this update")
            }

            sourceSection
            nativeSection

            changesSection

            Section {
                TextField("Message", text: $draft.message, prompt: Text("What changed"), axis: .vertical)
                if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && hasTargets {
                    Label("A message is required. Draft one from the commits, or ask Claude.", systemImage: "text.cursor")
                        .font(.geist(.caption)).foregroundStyle(.secondary)
                }
                Toggle("Critical: apply on this launch", isOn: $draft.critical)
                    .help("Users get the update the moment the app opens, instead of on the next launch")
                LabeledContent("Rollout") {
                    HStack {
                        Slider(value: $draft.rollout, in: 1...100, step: 1)
                        Text("\(Int(rollout))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                }
                .help("Share of users who get the update; raise it later from EAS")
            } header: {
                FormHeader(title: "Update", systemImage: "text.bubble", subtitle: "What users get")
            }

            Section {
                DisclosureGroup(isExpanded: $draft.showEscapeHatches) {
                    Label("Force runtime publishes the current main JS to the selected older runtime(s). Only safe for pure-JS changes that the installed binary can run. A mistake can crash every user on that version.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Tone.danger.color)
                        .font(.geist(.callout))
                    Toggle("Force runtime", isOn: $draft.forceRuntime)
                    if forceRuntime {
                        TextField("Type \(targets.sorted().joined(separator: ",")) to confirm", text: $draft.forceConfirmation)
                    }
                    Toggle("Skip the native fingerprint check", isOn: $draft.skipFingerprint)
                    Text("Only for builds with no v<version> tag to compare against. Without the check, nothing stops an update that needs native code the installed app doesn't have.")
                        .font(.geist(.caption)).foregroundStyle(.secondary)
                } label: {
                    // The whole row toggles, not just the chevron.
                    Button { withAnimation { showEscapeHatches.toggle() } } label: {
                        HStack {
                            Text("Escape hatches")
                            Label("Escape hatches", systemImage: "exclamationmark.shield").labelStyle(.iconOnly).foregroundStyle(Tone.danger.color)
                            if forceRuntime || skipFingerprint {
                                Chip(text: "ON", tone: .danger)
                            }
                            Spacer()
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }

            Section {
                HStack {
                    IconButton("Reset", systemImage: "arrow.counterclockwise", help: "Clear every option, the changes, Claude's review and the preview") { resetForm() }
                    Button("Preview (dry run)", systemImage: "eye") { preview() }
                        .disabled(!isValid)
                        .controlSize(.large)
                        .help(isValid ? "Run every check, including the native fingerprint, without publishing" : "Pick a source and write a message first")
                    Spacer()
                    if previewJob != nil && !previewIsCurrent {
                        Label("Options changed, preview again", systemImage: "arrow.triangle.2.circlepath")
                            .font(.geist(.caption, .medium)).foregroundStyle(Tone.warning.color)
                    }
                    Button("Publish OTA…", systemImage: "bolt.fill") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .tint(forceRuntime || skipFingerprint ? .red : nil)
                        .controlSize(.large)
                        .disabled(!canRun)
                        .opacity(canRun ? 1 : 0.45)
                        .help(canRun ? "Publish to \(channel)" : "Run a passing preview with these exact options first")
                }
            } header: {
                FormHeader(title: "Preview, then publish", systemImage: "checkmark.shield", subtitle: "Nothing is published until you confirm", tone: .success)
            } footer: {
                Text("Before publishing, ota.sh compares Expo's native fingerprint with the store build's (tag v<version>) and blocks updates the installed app can't run.")
            }

            if let job = model.jobs.job(id: draft.publishJobID) {
                Section {
                    HStack(spacing: 8) {
                        JobStatusIcon(status: job.status)
                        Text(job.title).lineLimit(1)
                        Spacer()
                        Text(job.status.rawValue.capitalized).font(.geist(.caption)).foregroundStyle(.secondary)
                        IconButton("Open in Jobs", systemImage: "arrow.up.forward.square", help: "Open this publish run in Jobs") { model.showJob(job) }
                    }
                    if let rt = job.otaResult?.blockedCurrentRuntime {
                        blockedHint(runtime: rt)
                    }
                } header: {
                    FormHeader(title: "Last publish", systemImage: "bolt", subtitle: "The most recent OTA published from this form", tone: .accent)
                }
            }

            if let job = previewJob {
                Section {
                    if let rt = job.otaResult?.blockedCurrentRuntime {
                        blockedHint(runtime: rt)
                    }
                    if let changes = job.otaResult?.updates.first(where: { $0.fingerprint == "mismatch" })?.nativeChanges, !changes.isEmpty {
                        NativeChangesList(changes: changes, limit: 8)
                    }
                    LogView(job: job).frame(minHeight: 240)
                } header: {
                    HStack {
                        FormHeader(title: "Preview result", systemImage: "doc.text.magnifyingglass",
                                   subtitle: job.status == .failed ? "The preview failed: see the log" : "What ota.sh would do",
                                   tone: job.status == .failed ? .danger : .accent)
                        Spacer()
                        IconButton("Open in Jobs", systemImage: "arrow.up.forward.square", help: "Open this preview in Jobs") { model.showJob(job) }
                        IconButton("Clear", systemImage: "xmark.circle", help: "Hide this preview (it stays in Jobs)") { clearPreview() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Publish OTA to \(channel)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Publish", role: forceRuntime || skipFingerprint ? .destructive : nil) { run() }
        } message: {
            Text("\(useCurrent ? "Main" : (shipAllOfMain ? "All of main to " : "Hotfix ") + targets.sorted().joined(separator: ", ")) · \(platform)\(cherryPickSHAs.isEmpty ? "" : " · \(cherryPickSHAs.count) cherry-pick(s)") · \(Int(rollout))%\(critical ? " · CRITICAL" : "")\(forceRuntime ? " · FORCE RUNTIME" : "")\(skipFingerprint ? " · NO NATIVE CHECK" : "")")
        }
        .task(id: candidatesKey) { await loadCandidates() }
        .task(id: mainCheckKey) { startMainCheck() }
    }

    // MARK: - Source

    private var sourceSection: some View {
        Section {
            Picker("Source", selection: $draft.source) {
                Text("Main").tag(Source.main)
                Text("Hotfix a release").tag(Source.hotfix)
            }
            .pickerStyle(.segmented)
            .help("Main ships what's on main to its own version; a hotfix cherry-picks fixes onto an older release")

            if source == .main && !forceRuntime {
                Text("Publishes origin/main to the version it's on. If main has native changes since that version's store build, the fingerprint check blocks it and you hotfix instead.")
                    .font(.geist(.caption)).foregroundStyle(.secondary)
            } else {
                if versions.isEmpty {
                    Text("No releases yet. Each store release tags vX.Y.Z.").foregroundStyle(.secondary)
                }
                ForEach(versions, id: \.self) { v in
                    Toggle("v\(v)", isOn: Binding(
                        get: { targets.contains(v) },
                        set: { if $0 { targets.insert(v) } else { targets.remove(v) } }))
                }
                mainCheckView
                if canCherryPick { commitPicker }
            }
        } header: {
            FormHeader(title: "Source", systemImage: "arrow.triangle.branch", subtitle: "Which code goes out")
        }
    }

    @ViewBuilder
    private var commitPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Fixes to cherry-pick").font(.geist(.callout, .semibold))
                Spacer()
                if let candidatesBase {
                    Text("on main since \(candidatesBase)").font(.geist(.caption)).foregroundStyle(.secondary)
                }
            }
            if !candidates.isEmpty, let base = candidatesBase, let native = nativeCommitsForPicker, !native.isEmpty {
                Label("\(native.count) commit(s) marked native change native code since \(base) (Expo fingerprint): picking one makes the hotfix need a store build.",
                      systemImage: "cpu")
                    .font(.geist(.caption)).foregroundStyle(Tone.warning.color)
            }
            if let candidatesError {
                FieldError(candidatesError)
            } else if targets.isEmpty {
                Text("Pick a version above.").font(.geist(.caption)).foregroundStyle(.secondary)
            } else if candidatesLoading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Loading commits on main…").font(.geist(.caption)).foregroundStyle(.secondary)
                }
            } else if candidates.isEmpty {
                Text("Main has no commits since that release.").font(.geist(.caption)).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(candidates) { c in
                        Toggle(isOn: Binding(
                            get: { pickedCommits.contains(c.sha) },
                            set: { if $0 { pickedCommits.insert(c.sha) } else { pickedCommits.remove(c.sha) } })) {
                            HStack(spacing: 6) {
                                Text(c.sha.prefix(7)).font(.code(.caption)).foregroundStyle(.secondary)
                                Text(c.subject).font(.geist(.callout)).lineLimit(1)
                                if nativeCommitsForPicker?.contains(c.sha) == true {
                                    Chip(text: "native", systemImage: "cpu", tone: .warning)
                                        .help("Changes a native fingerprint source since \(candidatesBase ?? "the release"): a hotfix with it needs a store build")
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: candidates.count > 8 ? 220 : nil)
            TextField("Other commits", text: $draft.cherryPicks, prompt: Text("Optional SHAs from other branches, comma separated"))
            Text("The first hotfix for a version creates release/<version> from its tag and pushes it; later ones reuse it.")
                .font(.geist(.caption)).foregroundStyle(.secondary)
        }
    }

    // MARK: - Native check

    private var nativeCheckIsCurrent: Bool { draft.nativeCheck != nil && draft.nativeCheckArgs == sourceArgs }

    /// Commits on main that changed a native source since the hotfix base, from
    /// a native check of main against that release (nil until it has run).
    private var nativeCommitsForPicker: Set<String>? {
        guard let target = mainCheck?.targets.first(where: { $0.tag == candidatesBase }), target.verdict != "error" else { return nil }
        return Set(target.changes.filter { !$0.isGitignore }.flatMap { $0.commits.map(\.sha) })
    }

    /// Main against each picked version, and the All of main / Picked fixes choice.
    @ViewBuilder
    private var mainCheckView: some View {
        if !mainCheckKey.isEmpty, project.hasScript("native-check.sh") {
            VStack(alignment: .leading, spacing: 8) {
                if let activity = draft.mainCheckActivity {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(activity).font(.geist(.caption)).foregroundStyle(.secondary)
                    }
                } else if let error = draft.mainCheckError {
                    HStack {
                        Label(error, systemImage: "exclamationmark.triangle.fill").font(.geist(.caption)).foregroundStyle(Tone.danger.color)
                        Spacer()
                        Button("Retry") { startMainCheck(force: true) }.controlSize(.small)
                    }
                } else if let check = mainCheck {
                    ForEach(check.targets) { t in
                        switch t.verdict {
                        case "same", "gitignore-only":
                            Label("Main has the same native code as the \(t.tag) store build\(t.verdict == "gitignore-only" ? " (only .gitignore differs)" : "").",
                                  systemImage: "checkmark.seal.fill")
                                .font(.geist(.callout)).foregroundStyle(Tone.success.color)
                        case "native":
                            DisclosureGroup {
                                NativeChangesList(changes: t.changes, limit: 6).padding(.top, 4)
                            } label: {
                                Label("Main has native changes since \(t.tag): only picked fixes can go to \(t.runtimeVersion) users.", systemImage: "cpu")
                                    .font(.geist(.callout)).foregroundStyle(Tone.warning.color)
                            }
                        default:
                            Label(t.error ?? "Couldn't check main against \(t.tag).", systemImage: "exclamationmark.triangle.fill")
                                .font(.geist(.caption)).foregroundStyle(Tone.danger.color)
                        }
                    }
                    Picker("Ship", selection: $draft.shipAllOfMain) {
                        Text("Picked fixes").tag(false)
                        Text("All of main").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .disabled(!mainCanShip)
                    .help(mainCanShip ? "Send everything on main, or only the fixes you pick" : "Main has native changes for at least one of these versions")
                    Text(shipAllOfMain
                         ? "Publishes origin/main as it is to \(targets.sorted().joined(separator: ", ")) users. ota.sh repeats the fingerprint check before publishing."
                         : mainCanShip ? "Or send only the fixes you pick below." : "Pick the fixes below; native ones are marked.")
                        .font(.geist(.caption)).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Checks main against the picked versions once per set of versions; the
    /// task lives in the draft, so it keeps going if you leave the tab.
    private func startMainCheck(force: Bool = false) {
        let key = mainCheckKey, draft = self.draft, repoPath = project.repoPath
        guard !key.isEmpty, project.hasScript("native-check.sh") else { return }
        if !force && draft.mainNativeKey == key && (draft.mainNativeCheck != nil || draft.mainCheckTask != nil) { return }
        draft.mainCheckTask?.cancel()
        draft.mainNativeKey = key
        draft.mainNativeCheck = nil
        draft.mainCheckError = nil
        draft.mainCheckActivity = "Checking main against v\(key.replacingOccurrences(of: ",", with: ", v")) (Expo fingerprint)…"
        draft.mainCheckTask = Task {
            do {
                let check = try await NativeCheck.load(repoPath: repoPath, args: ["--targets", key, "--force-runtime"])
                guard draft.mainNativeKey == key else { return }
                draft.mainNativeCheck = check
                if !(check.targets.allSatisfy(\.canShipOTA)) { draft.shipAllOfMain = false }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled && draft.mainNativeKey == key { draft.mainCheckError = error.localizedDescription }
            }
            if draft.mainNativeKey == key {
                draft.mainCheckActivity = nil
                draft.mainCheckTask = nil
            }
        }
    }

    private var nativeSection: some View {
        Section {
            if !project.hasScript("native-check.sh") {
                Notice(.info, "native-check.sh isn't in this repo yet",
                       message: "Add it under Settings → Release scripts (Add Missing). Previews still run the fingerprint check before publishing.")
            } else {
                HStack(spacing: 8) {
                    Button("Check Native Changes", systemImage: "cpu") { checkNative() }
                        .disabled(!hasTargets || draft.nativeActivity != nil)
                        .help("Compare exactly what would ship with the store build, using Expo's native fingerprint")
                    Spacer()
                    if let activity = draft.nativeActivity {
                        ProgressView().controlSize(.small)
                        Text(activity).font(.geist(.caption)).foregroundStyle(.secondary)
                        Button("Cancel") { draft.nativeTask?.cancel() }.controlSize(.small)
                    }
                }
                if let error = draft.nativeError {
                    Notice(.danger, "The native check didn't finish", message: error)
                }
                if let check = draft.nativeCheck {
                    if !nativeCheckIsCurrent {
                        Label("Options changed since this check", systemImage: "arrow.triangle.2.circlepath")
                            .font(.geist(.caption, .medium)).foregroundStyle(Tone.warning.color)
                    }
                    ForEach(check.targets) { t in
                        VStack(alignment: .leading, spacing: 10) {
                            if check.targets.count > 1 {
                                Text(t.target == "current" ? "Main" : "v\(t.runtimeVersion)").font(.geist(.callout, .semibold))
                            }
                            NativeVerdictRow(target: t).font(.geist(.callout, .medium))
                            NativeChangesList(changes: t.changes)
                        }
                    }
                }
            }
        } header: {
            FormHeader(title: "Native check", systemImage: "cpu", subtitle: "Store build needed, or can it be an OTA?", tone: .warning)
        } footer: {
            Text("Decided by Expo's native fingerprint, not by file names. Native: the app config (minus version numbers), files it uses (icons, splash, Firebase config), config plugins, native modules and their versions, React Native's version, package.json scripts and patches/ that touch native code. JS (patches to it included), assets and version bumps aren't.")
        }
    }

    private func runNative(_ args: [String], _ apply: @escaping @MainActor (NativeCheck) -> Void) {
        let draft = self.draft, repoPath = project.repoPath
        draft.nativeTask?.cancel()
        draft.nativeError = nil
        draft.nativeActivity = "Comparing with the store build (Expo fingerprint)…"
        draft.nativeTask = Task {
            do {
                apply(try await NativeCheck.load(repoPath: repoPath, args: args))
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { draft.nativeError = error.localizedDescription }
            }
            draft.nativeActivity = nil
            draft.nativeTask = nil
        }
    }

    private func checkNative() {
        let args = sourceArgs, draft = self.draft
        runNative(args) { check in
            draft.nativeCheck = check
            draft.nativeCheckArgs = args
        }
    }

    private func blockedHint(runtime: String) -> some View {
        Notice(.warning, "Main has native changes the \(runtime) store build doesn't have",
               message: "Those changes ship in the next store release. To fix \(runtime) users now, publish only the fix commits as a hotfix.",
               systemImage: "cpu") {
            Button("Hotfix \(runtime) Instead", systemImage: "bandage") {
                source = .hotfix
                targets = [runtime]
            }
            .padding(.top, 4)
            .help("Switch to Hotfix with \(runtime) selected")
        }
    }

    /// Reloads the candidate list when the hotfix target changes.
    private var candidatesKey: String { canCherryPick ? targets.sorted().first ?? "" : "" }

    private func loadCandidates() async {
        guard canCherryPick, let version = targets.sorted().first else {
            candidates = []; candidatesBase = nil; candidatesError = nil
            return
        }
        candidatesLoading = true
        defer { candidatesLoading = false }
        do {
            candidates = try await CandidateCommit.load(repoPath: project.repoPath, since: "v\(version)", branch: "origin/main")
            candidatesBase = "v\(version)"
            candidatesError = nil
            pickedCommits.formIntersection(candidates.map(\.sha))
        } catch is CancellationError {
        } catch {
            candidates = []
            candidatesError = error.localizedDescription
        }
    }

    // MARK: - Changes and Claude

    private var changesSection: some View {
        Section {
            HStack(spacing: 10) {
                Button("Draft from Commits", systemImage: "text.badge.plus") { draftFromCommits() }
                    .disabled(!hasTargets || aiActivity != nil)
                    .help("Write the update message from the commits since the last OTA")
                Button("Ask Claude", systemImage: "sparkles") { askClaude() }
                    .help("Claude Code on this Mac reviews the changes: risk, native concerns, what to test")
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasTargets || aiActivity != nil)
                    // A disabled prominent button keeps its tint in a grouped Form; dim it.
                    .opacity(!hasTargets || aiActivity != nil ? 0.45 : 1)
                Spacer()
                if let aiActivity {
                    ProgressView().controlSize(.small)
                    Text(aiActivity).font(.geist(.caption)).foregroundStyle(.secondary)
                    Button("Cancel") { aiTask?.cancel() }.controlSize(.small).help("Stop reading the changes or the review")
                } else if context != nil || review != nil || aiError != nil {
                    Button("Clear", systemImage: "xmark.circle") { clearChanges() }
                        .controlSize(.small)
                        .help("Forget the loaded changes and Claude's review")
                }
            }

            if let aiError {
                Notice(.danger, "That didn't work", message: aiError)
            }

            if let context, contextIsCurrent {
                ForEach(context.errors, id: \.self) { Notice(.danger, $0) }
                ForEach(context.targets) { ChangesSummary(target: $0) }
            } else if context != nil {
                Label("Options changed since these changes were loaded", systemImage: "arrow.triangle.2.circlepath")
                    .font(.geist(.caption, .medium)).foregroundStyle(Tone.warning.color)
            }

            if let review {
                ClaudeReviewView(review: review, apply: { apply(review) }, askAgain: askAgain,
                                 dismiss: { self.review = nil })
            }
        } header: {
            FormHeader(title: "Changes", systemImage: "list.bullet.rectangle", subtitle: "What's in this update, and a second opinion", tone: .info)
        } footer: {
            Text("Ask Claude runs Claude Code on this Mac with your Claude account (no API key), with no tools: it only sees the commits and diff above.")
        }
    }

    private func loadContext() async throws -> OTAContext {
        if let context, contextIsCurrent { return context }
        aiActivity = "Reading changes…"
        let args = sourceArgs
        let loaded = try await OTAContext.load(repoPath: project.repoPath, args: args)
        context = loaded
        contextArgs = args
        return loaded
    }

    private func draftFromCommits() {
        runAI {
            let context = try await loadContext()
            if context.draftMessage.isEmpty {
                aiError = "Nothing to draft from: no previous OTA or build tag to compare with. Write the message, or ask Claude."
            } else {
                message = context.draftMessage
            }
        }
    }

    private func askClaude() {
        runAI {
            let context = try await loadContext()
            aiActivity = "Claude is reviewing \(context.targets.reduce(0) { $0 + $1.commits.count }) commits…"
            let options = "platform \(platform), rollout \(Int(rollout))%, critical \(critical ? "on" : "off"), force-runtime \(forceRuntime ? "on" : "off")"
            review = try await ClaudeCLI.review(project: project.ref, context: context, native: nativeCheckIsCurrent ? draft.nativeCheck : nil, options: options,
                                                model: claudeModel.isEmpty ? nil : claudeModel)
        }
    }

    private func runAI(_ work: @escaping @MainActor () async throws -> Void) {
        aiTask?.cancel()
        aiError = nil
        aiTask = Task {
            do {
                try await work()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { aiError = error.localizedDescription }
            }
            aiActivity = nil
            aiTask = nil
        }
    }

    /// Re-reads the changes (main may have moved) and asks for a fresh review.
    private func askAgain() {
        context = nil
        review = nil
        askClaude()
    }

    private func clearChanges() {
        aiTask?.cancel()
        context = nil
        contextArgs = []
        review = nil
        aiError = nil
    }

    private func clearPreview() {
        previewJobID = nil
        previewArgs = []
    }

    /// Back to a blank form. A running preview job keeps running in Jobs.
    private func resetForm() {
        clearChanges()
        clearPreview()
        platform = "all"
        channel = "preview"
        source = .main
        targets = []
        pickedCommits = []
        message = ""
        critical = false
        rollout = 100
        cherryPicks = ""
        forceRuntime = false
        forceConfirmation = ""
        skipFingerprint = false
        showEscapeHatches = false
        draft.publishJobID = nil
        draft.nativeTask?.cancel()
        draft.nativeCheck = nil
        draft.nativeCheckArgs = []
        draft.nativeError = nil
    }

    private func apply(_ review: ClaudeReview) {
        message = review.suggestedMessage
        critical = review.suggestCritical
        rollout = Double(min(max(review.suggestedRollout, 1), 100))
    }

    // MARK: - Jobs

    private func preview() {
        previewArgs = args
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .preview, title: "OTA preview (\(channel))",
                                         script: "scripts/ota.sh", args: args + ["--dry-run"], extraEnv: extraEnv))
        previewJobID = job.id
    }

    private func run() {
        let job = model.jobs.enqueue(Job(project: project.ref, kind: .ota, title: "OTA \(channel): \(message.prefix(40))",
                                         script: "scripts/ota.sh", args: args + ["--yes"], extraEnv: extraEnv))
        draft.publishJobID = job.id
        model.showJob(job)
    }
}

/// The commits and files an OTA would ship for one target.
private struct ChangesSummary: View {
    let target: OTAContext.Target

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(target.target == "current" ? "Main" : "Hotfix \(target.target) (\(target.source))").font(.geist(.callout, .semibold))
                Text("runtime \(target.runtimeVersion)").font(.geist(.caption)).foregroundStyle(.secondary)
                Spacer()
                Text("\(target.commits.count) commits · \(target.files.count) files").font(.geist(.caption)).foregroundStyle(.secondary)
            }
            Text(target.sinceDescription).font(.geist(.caption)).foregroundStyle(.secondary)
            DisclosureGroup("Commits") {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(target.commits.prefix(40)) { c in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(c.sha.prefix(7)).font(.code(.caption)).foregroundStyle(.secondary)
                            Text(c.subject).font(.geist(.caption)).lineLimit(1)
                            if c.cherryPick { Text("cherry-pick").font(.geist(.caption2)).foregroundStyle(.tint) }
                        }
                    }
                }
            }
            .font(.geist(.caption))
        }
        .padding(.vertical, 4)
    }
}

struct ClaudeReviewView: View {
    let review: ClaudeReview
    let apply: () -> Void
    let askAgain: () -> Void
    let dismiss: () -> Void

    private var riskColor: Color {
        switch review.risk {
        case "high": Tone.danger.color
        case "medium": Tone.warning.color
        default: Tone.success.color
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.tint)
                Text("Claude's review").font(.geist(.headline))
                Text("\(review.risk.capitalized) risk")
                    .font(.geist(.caption, .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(riskColor.opacity(0.15), in: .capsule)
                    .foregroundStyle(riskColor)
                Spacer()
                IconButton("Ask Again", systemImage: "arrow.clockwise", help: "Re-read the changes and get a fresh review", action: askAgain)
                Button("Apply Suggestions", systemImage: "wand.and.stars", action: apply)
                    .buttonStyle(.borderedProminent)
                    .help("Use Claude's message, critical setting and rollout")
                IconButton("Dismiss", systemImage: "xmark", help: "Hide this review", action: dismiss)
            }
            Text(review.summary)
            Text(review.userImpact).foregroundStyle(.secondary)
            bullets("Why", review.riskReasons, color: .primary)
            bullets("Native concerns", review.nativeConcerns, color: Tone.warning.color)
            bullets("Check on a preview build", review.testFocus, color: .primary)
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Message", value: review.suggestedMessage)
                LabeledContent("Critical", value: review.suggestCritical ? "Yes: \(review.criticalReason)" : "No: \(review.criticalReason)")
                LabeledContent("Rollout", value: "\(review.suggestedRollout)%")
            }
            .font(.geist(.callout))
            Text("Suggestions only. The native fingerprint check still decides whether the update can be published.")
                .font(.geist(.caption2)).foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(.tint.opacity(0.06), in: .rect(cornerRadius: 10, style: .continuous))
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func bullets(_ title: String, _ items: [String], color: Color) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.geist(.caption, .semibold)).foregroundStyle(.secondary)
                ForEach(items, id: \.self) { Text("• \($0)").font(.geist(.callout)).foregroundStyle(color) }
            }
        }
    }
}

/// A commit on main that could be cherry-picked into a hotfix.
struct CandidateCommit: Identifiable, Sendable {
    var sha: String
    var subject: String
    var id: String { sha }

    static func load(repoPath: String, since base: String, branch: String) async throws -> [CandidateCommit] {
        let command = "git fetch --quiet --tags origin 2>/dev/null; git log --no-merges --format=%H%x1f%s "
            + Shell.quote("\(base)..\(branch)") + " --"
        let out = try await ScriptProcess.capture(command: command, directory: repoPath, environment: JobEnvironment.base())
        guard out.termination.succeeded else {
            throw HarborError("Couldn't list commits since \(base): \(out.stderr.suffix(200))")
        }
        return out.stdout.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\u{1f}", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            return CandidateCommit(sha: String(parts[0]), subject: String(parts[1]))
        }
    }
}
