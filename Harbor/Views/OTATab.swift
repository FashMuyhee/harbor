import SwiftUI

struct OTATab: View {
    @Environment(AppModel.self) private var model
    @AppStorage(ClaudeCLI.modelKey) private var claudeModel = ""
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
    @State private var skipFingerprint = false
    @State private var showEscapeHatches = false
    @State private var previewJobID: UUID?
    @State private var previewArgs: [String] = []
    @State private var confirming = false

    // Changes and Claude review
    @State private var context: OTAContext?
    @State private var contextArgs: [String] = []
    @State private var review: ClaudeReview?
    @State private var aiTask: Task<Void, Never>?
    @State private var aiActivity: String?
    @State private var aiError: String?

    private var versions: [String] {
        Array((model.status.reports[project.id]?.git.releaseBranches ?? []).map(\.version).prefix(4))
    }

    /// Which builds and where from: shared by ota.sh and ota-context.sh.
    private var sourceArgs: [String] {
        var a: [String] = useCurrent && !forceRuntime ? ["--current"] : ["--targets", targets.sorted().joined(separator: ",")]
        a += ["--channel", channel]
        let shas = cherryPicks.split(whereSeparator: { $0 == "," || $0.isWhitespace }).joined(separator: ",")
        if !shas.isEmpty { a += ["--cherry-pick", shas] }
        if forceRuntime { a.append("--force-runtime") }
        return a
    }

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
        forceRuntime ? ["OTA_FORCE_RUNTIME_CONFIRM": forceConfirmation.trimmingCharacters(in: .whitespaces)] : [:]
    }

    private var hasTargets: Bool { (useCurrent && !forceRuntime) || !targets.isEmpty }

    private var isValid: Bool {
        let forceOK = !forceRuntime || forceConfirmation.trimmingCharacters(in: .whitespaces) == targets.sorted().joined(separator: ",")
        return hasTargets && forceOK && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var previewJob: Job? { model.jobs.job(id: previewJobID) }
    private var previewIsCurrent: Bool { previewJob != nil && previewArgs == args }
    private var canRun: Bool { isValid && previewIsCurrent && previewJob?.status == .succeeded }
    private var contextIsCurrent: Bool { context != nil && contextArgs == sourceArgs }

    var body: some View {
        if !project.hasScript("ota.sh") {
            ContentUnavailableView("scripts/ota.sh not found", systemImage: "bolt.slash",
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

            Section("Installed versions") {
                Toggle("Current main (its own runtime)", isOn: $useCurrent).disabled(forceRuntime)
                if versions.isEmpty {
                    Text("No release/* branches yet. They're created by a release.").foregroundStyle(.secondary)
                }
                ForEach(versions, id: \.self) { v in
                    Toggle("release/\(v)", isOn: Binding(
                        get: { targets.contains(v) },
                        set: { if $0 { targets.insert(v) } else { targets.remove(v) } }))
                    .disabled(useCurrent && !forceRuntime)
                }
            }

            changesSection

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
                DisclosureGroup(isExpanded: $showEscapeHatches) {
                    Label("Force runtime publishes the current main JS to the selected older runtime(s). Only safe for pure-JS changes that the installed binary can run. A mistake can crash every user on that version.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                    Toggle("Force runtime", isOn: $forceRuntime)
                    if forceRuntime {
                        TextField("Type \(targets.sorted().joined(separator: ",")) to confirm", text: $forceConfirmation)
                    }
                    Toggle("Skip the native fingerprint check", isOn: $skipFingerprint)
                    Text("Only for builds with no v<version> tag to compare against. Without the check, nothing stops an update that needs native code the installed app doesn't have.")
                        .font(.caption).foregroundStyle(.secondary)
                } label: {
                    // The whole row toggles, not just the chevron.
                    Button { withAnimation { showEscapeHatches.toggle() } } label: {
                        HStack {
                            Text("Escape hatches")
                            if forceRuntime || skipFingerprint {
                                Text("ON").font(.caption2.weight(.bold)).foregroundStyle(.red)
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
                    Button("Preview (dry run)", systemImage: "eye") { preview() }.disabled(!isValid)
                    Spacer()
                    if previewJob != nil && !previewIsCurrent {
                        Text("Options changed, preview again.").font(.caption).foregroundStyle(.orange)
                    }
                    Button("Publish OTA…", systemImage: "bolt.fill") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .tint(forceRuntime || skipFingerprint ? .red : nil)
                        .disabled(!canRun)
                }
            } footer: {
                Text("Before publishing, ota.sh compares Expo's native fingerprint with the store build's (tag v<version>) and blocks updates the installed app can't run.")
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
            Button("Publish", role: forceRuntime || skipFingerprint ? .destructive : nil) { run() }
        } message: {
            Text("\(useCurrent && !forceRuntime ? "Current main" : targets.sorted().joined(separator: ", ")) · \(platform) · \(Int(rollout))%\(critical ? " · CRITICAL" : "")\(forceRuntime ? " · FORCE RUNTIME" : "")\(skipFingerprint ? " · NO NATIVE CHECK" : "")")
        }
        .onDisappear { aiTask?.cancel() }
    }

    // MARK: - Changes and Claude

    private var changesSection: some View {
        Section {
            HStack(spacing: 10) {
                Button("Draft from Commits", systemImage: "text.badge.plus") { draft() }
                    .disabled(!hasTargets || aiActivity != nil)
                Button("Ask Claude", systemImage: "sparkles") { askClaude() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasTargets || aiActivity != nil)
                    // A disabled prominent button keeps its tint in a grouped Form; dim it.
                    .opacity(!hasTargets || aiActivity != nil ? 0.45 : 1)
                Spacer()
                if let aiActivity {
                    ProgressView().controlSize(.small)
                    Text(aiActivity).font(.caption).foregroundStyle(.secondary)
                    Button("Cancel") { aiTask?.cancel() }.controlSize(.small)
                }
            }

            if let aiError {
                Label(aiError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }

            if let context, contextIsCurrent {
                ForEach(context.errors, id: \.self) { Label($0, systemImage: "xmark.octagon.fill").foregroundStyle(.red) }
                ForEach(context.targets) { ChangesSummary(target: $0) }
            } else if context != nil {
                Text("Options changed since these changes were loaded.").font(.caption).foregroundStyle(.orange)
            }

            if let review {
                ClaudeReviewView(review: review) { apply(review) }
            }
        } header: {
            Text("Changes")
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

    private func draft() {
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
            review = try await ClaudeCLI.review(project: project.ref, context: context, options: options,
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
        model.showJob(job)
    }
}

/// The commits and files an OTA would ship for one target.
private struct ChangesSummary: View {
    let target: OTAContext.Target

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(target.target == "current" ? "Current main" : "release/\(target.target)").font(.callout.weight(.semibold))
                Text("runtime \(target.runtimeVersion)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(target.commits.count) commits · \(target.files.count) files").font(.caption).foregroundStyle(.secondary)
            }
            Text(target.sinceDescription).font(.caption).foregroundStyle(.secondary)
            if !target.nativeRiskFiles.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Label("Touches files that can affect native code", systemImage: "cpu")
                        .font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    ForEach(target.nativeRiskFiles.prefix(8), id: \.self) {
                        Text($0).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    if target.nativeRiskFiles.count > 8 {
                        Text("+\(target.nativeRiskFiles.count - 8) more").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.08), in: .rect(cornerRadius: 8))
            }
            DisclosureGroup("Commits") {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(target.commits.prefix(40)) { c in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(c.sha.prefix(7)).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Text(c.subject).font(.caption).lineLimit(1)
                            if c.cherryPick { Text("cherry-pick").font(.caption2).foregroundStyle(.tint) }
                        }
                    }
                }
            }
            .font(.caption)
        }
        .padding(.vertical, 4)
    }
}

struct ClaudeReviewView: View {
    let review: ClaudeReview
    let apply: () -> Void

    private var riskColor: Color {
        switch review.risk {
        case "high": .red
        case "medium": .orange
        default: .green
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.tint)
                Text("Claude's review").font(.headline)
                Text("\(review.risk.capitalized) risk")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(riskColor.opacity(0.15), in: .capsule)
                    .foregroundStyle(riskColor)
                Spacer()
                Button("Apply Suggestions", action: apply)
                    .help("Use Claude's message, critical setting and rollout")
            }
            Text(review.summary)
            Text(review.userImpact).foregroundStyle(.secondary)
            bullets("Why", review.riskReasons, color: .primary)
            bullets("Native concerns", review.nativeConcerns, color: .orange)
            bullets("Check on a preview build", review.testFocus, color: .primary)
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Message", value: review.suggestedMessage)
                LabeledContent("Critical", value: review.suggestCritical ? "Yes: \(review.criticalReason)" : "No: \(review.criticalReason)")
                LabeledContent("Rollout", value: "\(review.suggestedRollout)%")
            }
            .font(.callout)
            Text("Suggestions only. The native fingerprint check still decides whether the update can be published.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(.tint.opacity(0.06), in: .rect(cornerRadius: 10, style: .continuous))
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func bullets(_ title: String, _ items: [String], color: Color) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(items, id: \.self) { Text("• \($0)").font(.callout).foregroundStyle(color) }
            }
        }
    }
}
