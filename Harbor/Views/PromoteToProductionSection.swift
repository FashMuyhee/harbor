import SwiftUI

/// Release tab section: move a version that's already uploaded (TestFlight,
/// a Play test track) to production. Check reads and validates; Promote acts.
struct PromoteToProductionSection: View {
    @Environment(AppModel.self) private var model
    let project: Project

    @State private var pickedVersion: String?
    @State private var includeIOS = true
    @State private var includePlay = true
    @State private var iosBuild = ""
    @State private var playCode = ""
    @State private var fromTrack = "internal"
    @State private var whatsNew = ""
    @State private var releaseType = "AFTER_APPROVAL"
    @State private var checkJobID: UUID?
    @State private var checkedInputs: Inputs?
    /// Stores that passed the last Check ("ios", "play"). Promote acts on
    /// these only, so one store failing doesn't hold back the other.
    @State private var outcome = CheckOutcome()
    @State private var confirming = false

    struct Inputs: Equatable {
        var version: String, ios: Bool, play: Bool, iosBuild: String, playCode: String
        var fromTrack: String, whatsNew: String, releaseType: String
    }

    private var versions: [String] { Array((model.status.reports[project.id]?.git.releasedVersions ?? []).prefix(4)) }
    private var version: String? { pickedVersion ?? versions.first }

    private var inputs: Inputs? {
        guard let version else { return nil }
        return Inputs(version: version, ios: includeIOS && project.supportsIOS, play: includePlay && project.supportsAndroid,
                      iosBuild: iosBuild.trimmingCharacters(in: .whitespaces), playCode: playCode.trimmingCharacters(in: .whitespaces),
                      fromTrack: fromTrack, whatsNew: whatsNew, releaseType: releaseType)
    }

    private var isValid: Bool {
        guard let i = inputs, i.ios || i.play else { return false }
        if i.ios && (i.iosBuild.isEmpty || i.whatsNew.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { return false }
        if i.play && i.playCode.isEmpty { return false }
        return true
    }

    private var checkJob: Job? { model.jobs.job(id: checkJobID) }
    private var checkIsCurrent: Bool { checkJob != nil && checkedInputs == inputs }
    private var checkFinished: Bool { checkJob.map { !$0.status.isActive } ?? false }
    /// What Promote will do: the included stores that passed the check.
    private var promotable: Inputs? {
        guard var i = inputs, checkIsCurrent, checkFinished else { return nil }
        i.ios = i.ios && outcome.passed.contains("ios")
        i.play = i.play && outcome.passed.contains("play")
        return i.ios || i.play ? i : nil
    }
    private var skipped: [String] {
        guard let i = inputs, let p = promotable else { return [] }
        return [i.ios && !p.ios ? "App Store" : nil, i.play && !p.play ? "Google Play" : nil].compactMap(\.self)
    }
    private var canPromote: Bool { isValid && promotable != nil }

    var body: some View {
        if versions.isEmpty {
            Section {
                Text("No released versions yet. Release one to TestFlight / a Play test track first.").foregroundStyle(.secondary)
            } header: {
                FormHeader(title: "Promote to production", systemImage: "arrow.up.circle", subtitle: "Ship a tested build to everyone", tone: .success)
            }
        } else {
            Section {
                Picker("Version", selection: Binding(get: { version ?? "" }, set: { pickedVersion = $0 })) {
                    ForEach(versions, id: \.self) { Text($0).tag($0) }
                }
            } header: {
                FormHeader(title: "Promote to production", systemImage: "arrow.up.circle", subtitle: "Ship a tested build to everyone", tone: .success)
            } footer: {
                Text("For a version already on TestFlight and a Play test track. Set up each store below, then Check and Promote both together.")
            }

            if project.supportsIOS { iosSection }
            if project.supportsAndroid { playSection }

            commonSection
                .confirmationDialog("Promote \(version ?? "") to production?", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Promote") { if let p = promotable { run(p, commit: true) } }
                } message: {
                    Text(summary)
                }
                .task(id: version) { fillDefaults() }
        }
    }

    private var iosSection: some View {
        Section {
            Toggle("Submit for App Review", isOn: $includeIOS)
            if includeIOS {
                TextField("Build number", text: $iosBuild, prompt: Text("TestFlight build, e.g. 65"))
                Picker("Release", selection: $releaseType) {
                    Text("Automatically after approval").tag("AFTER_APPROVAL")
                    Text("Manually, when I release it").tag("MANUAL")
                }
            }
        } header: {
            PlatformHeader(title: "App Store", systemImage: "apple.logo", included: includeIOS)
        }
    }

    private var playSection: some View {
        Section {
            Toggle("Move to production at 100%", isOn: $includePlay)
            if includePlay {
                TextField("versionCode", text: $playCode, prompt: Text("e.g. 61"))
                Picker("From track", selection: $fromTrack) {
                    Text("Internal testing").tag("internal")
                    Text("Closed testing (alpha)").tag("alpha")
                    Text("Open testing (beta)").tag("beta")
                }
            }
        } header: {
            PlatformHeader(title: "Google Play", systemImage: "smartphone", included: includePlay)
        }
    }

    private var commonSection: some View {
        Section {
            TextField("What's New", text: $whatsNew, prompt: Text("Release notes for both stores"), axis: .vertical)
                .lineLimit(3...8)
            HStack {
                Button("Check", systemImage: "checklist") { if let i = inputs { run(i, commit: false) } }
                    .help("Read both stores and validate the change without committing it")
                    .disabled(!isValid)
                Spacer()
                if checkJob != nil && !checkIsCurrent {
                    Label("Options changed, check again", systemImage: "arrow.triangle.2.circlepath").font(.geist(.caption, .medium)).foregroundStyle(Tone.warning.color)
                } else if !skipped.isEmpty {
                    Label("\(skipped.joined(separator: " and ")) failed the check; Promote skips it", systemImage: "xmark.octagon.fill").font(.geist(.caption, .medium)).foregroundStyle(Tone.danger.color)
                }
                Button("Promote to Production…", systemImage: "arrow.up.circle.fill") { confirming = true }
                    .help(canPromote ? "Submit for review and move the Play release to production" : "Fill in each store and run Check first")
                    .buttonStyle(.borderedProminent)
                    .disabled(!canPromote)
                    .opacity(canPromote ? 1 : 0.45)
            }
            if let job = checkJob {
                HStack {
                    JobStatusIcon(status: job.status)
                    Text("Check").font(.geist(.callout, .semibold))
                    Spacer()
                    IconButton("Open in Jobs", systemImage: "arrow.up.forward.square", help: "Open this check in Jobs") { model.showJob(job) }
                    IconButton("Clear", systemImage: "xmark.circle", help: "Hide this check (it stays in Jobs)") { checkJobID = nil; checkedInputs = nil }
                }
                LogView(job: job).frame(minHeight: 140, maxHeight: 220)
            }
        } header: {
            FormHeader(title: "Both stores", systemImage: "square.stack.3d.up", subtitle: "Check first; each store goes ahead on its own")
        } footer: {
            Text("Check reads both stores and validates the Play change without committing it; Promote submits the App Store version for review and moves the Play release to production. Each store goes ahead on its own: one failing the check doesn't stop the other.")
        }
    }

    private var summary: String {
        guard let i = promotable else { return "" }
        return [
            i.ios ? "App Store: submit \(i.version) (\(i.iosBuild)) for review, release \(i.releaseType == "MANUAL" ? "manually" : "automatically after approval")." : nil,
            i.play ? "Google Play: \(i.version) (\(i.playCode)) from \(i.fromTrack) to production at 100%." : nil,
            skipped.isEmpty ? nil : "Skipped (failed the check): \(skipped.joined(separator: ", "))."
        ].compactMap(\.self).joined(separator: "\n")
    }

    /// Build numbers for the picked version: app.version.json when it's that
    /// version, else the newest matching TestFlight build / Play release.
    private func fillDefaults() {
        guard let version else { return }
        let store = model.store.snapshots[project.id]
        if let local = LocalVersionFile.read(repoPath: project.repoPath), local.version == version {
            iosBuild = local.iosBuildNumber
            playCode = String(local.androidVersionCode)
        } else {
            iosBuild = store?.ios?.builds.first { $0.version == version }?.buildNumber ?? ""
            playCode = store?.play?.first { $0.track == fromTrack }?.releases?
                .first { $0.name?.contains(version) == true }?.versionCodes?.first ?? ""
        }
    }

    private func run(_ i: Inputs, commit: Bool) {
        let ref = project.ref
        let outcome = CheckOutcome()
        if !commit { self.outcome = outcome }
        let ascAppID = project.ascAppID, package = project.androidPackage
        let job = model.jobs.runInApp(
            project: ref,
            title: "\(commit ? "Promote" : "Check") \(i.version) to production",
            summary: [commit ? "--promote" : "--check", i.version] + (i.ios ? ["--ios", i.iosBuild] : []) + (i.play ? ["--play", i.playCode] : [])
        ) { log in
            var failures: [String] = []
            if i.ios {
                do {
                    guard let creds = ASCCredentials.load(ref.id) else { throw HarborError("No App Store Connect key in Settings.") }
                    guard !ascAppID.isEmpty else { throw HarborError("No App Store Connect app ID in Settings.") }
                    try await StorePromotion.submitAppStore(
                        .init(appID: ascAppID, version: i.version, buildNumber: i.iosBuild, whatsNew: i.whatsNew, releaseType: i.releaseType),
                        credentials: creds, commit: commit, log: log)
                    if !commit { outcome.passed.insert("ios") }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    log("✗ App Store: \(error.localizedDescription)")
                    failures.append("App Store")
                }
            }
            if i.play {
                do {
                    guard let account = PlayServiceAccount.load(ref.id) else { throw HarborError("No Play service account in Settings.") }
                    try await StorePromotion.promotePlay(
                        .init(packageName: package, versionCode: i.playCode, versionName: i.version, fromTrack: i.fromTrack, releaseNotes: i.whatsNew),
                        account: account, commit: commit, log: log)
                    if !commit { outcome.passed.insert("play") }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    log("✗ Google Play: \(error.localizedDescription)")
                    failures.append("Google Play")
                }
            }
            if !failures.isEmpty { throw HarborError("\(failures.joined(separator: " and ")) failed") }
        }
        if commit {
            model.showJob(job)
        } else {
            checkJobID = job.id
            checkedInputs = inputs
        }
    }
}

/// A store's section header in Promote to production: dims when that store is left out.
private struct PlatformHeader: View {
    let title: String
    let systemImage: String
    let included: Bool

    var body: some View {
        HStack(spacing: 6) {
            FormHeader(title: title, systemImage: systemImage, tone: included ? .accent : .neutral)
            Spacer()
            Chip(text: included ? "Included" : "Skipped", systemImage: included ? "checkmark" : "minus", tone: included ? .accent : .neutral)
        }
    }
}
