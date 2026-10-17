import SwiftUI
import UniformTypeIdentifiers

/// Add App, as five steps: choose the repo, check it, confirm the details,
/// set up the release scripts, review. Each step says what it needs, and
/// Continue stays off until it has it.
struct AddProjectSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    enum Step: Int, CaseIterable, Identifiable {
        case choose, check, details, scripts, review
        var id: Int { rawValue }

        var title: String {
            switch self {
            case .choose: "Choose the repo"
            case .check: "Check it"
            case .details: "App details"
            case .scripts: "Release scripts"
            case .review: "Review and add"
            }
        }

        var subtitle: String {
            switch self {
            case .choose: "An Expo app on this Mac"
            case .check: "What Harbor found"
            case .details: "Name, platforms, store IDs"
            case .scripts: "What Harbor writes"
            case .review: "Nothing is committed"
            }
        }

        var systemImage: String {
            switch self {
            case .choose: "folder.badge.plus"
            case .check: "checklist"
            case .details: "app.badge"
            case .scripts: "doc.badge.gearshape"
            case .review: "checkmark.seal"
            }
        }
    }

    @State private var step: Step = .choose
    @State private var reached: Step = .choose
    @State private var repoURL: URL?
    @State private var choosing = false
    @State private var detecting = false
    @State private var detected = DetectedProject()
    @State private var writeScripts = true
    @State private var addError: String?
    @State private var dropTargeted = false

    var body: some View {
        HStack(spacing: 0) {
            rail
                .frame(width: 236)
                .background(.background.secondary)
            Divider()
            VStack(spacing: 0) {
                header
                ScrollView {
                    content
                        .padding(.horizontal, 28)
                        .padding(.bottom, 24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(step)
                        .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
                }
                Divider()
                footer
            }
        }
        .frame(width: 820, height: 620)
        .animation(.smooth(duration: 0.3), value: step)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            choose(url)
        }
    }

    // MARK: - Rail

    private var rail: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                IconBadge(systemImage: "plus", tone: .accent, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Add an app").font(.geist(.headline))
                    Text("Step \(step.rawValue + 1) of \(Step.allCases.count)").font(.geist(.caption)).foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 22)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Step.allCases) { s in railRow(s) }
            }

            Spacer()

            Label {
                Text("Harbor never commits or pushes while adding an app. You can change all of this later in the app's Settings.")
                    .font(.geist(.caption)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "lock.shield").foregroundStyle(Tone.success.color)
            }
        }
        .padding(20)
    }

    private func railRow(_ s: Step) -> some View {
        let done = s.rawValue < step.rawValue
        let current = s == step
        let reachable = s.rawValue <= reached.rawValue && !detecting
        return Button { if reachable { step = s } } label: {
            HStack(spacing: 11) {
                ZStack {
                    Circle().fill(current ? AnyShapeStyle(.tint) : done ? AnyShapeStyle(Tone.success.color.opacity(0.16)) : AnyShapeStyle(.quaternary.opacity(0.6)))
                    if done {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Tone.success.color)
                    } else {
                        Text("\(s.rawValue + 1)").font(.geist(size: 11, .semibold))
                            .foregroundStyle(current ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                    }
                }
                .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 0) {
                    Text(s.title).font(.geist(.callout, current ? .semibold : .medium))
                        .foregroundStyle(current || done ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    Text(s.subtitle).font(.geist(.caption2, .regular)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(current ? AnyShapeStyle(.tint.opacity(0.1)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 9, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!reachable)
        .help(reachable ? "Go to \(s.title.lowercased())" : "Finish the earlier steps first")
    }

    // MARK: - Header and footer

    private var header: some View {
        HStack(spacing: 12) {
            IconBadge(systemImage: step.systemImage, tone: .accent, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title).font(.geist(.title2))
                Text(stepExplanation).font(.geist(.callout)).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 28)
        .padding(.top, 24)
        .padding(.bottom, 18)
    }

    private var stepExplanation: String {
        switch step {
        case .choose: "Pick the folder that holds the app's package.json and app config."
        case .check: "Harbor reads the repo, its Expo config and eas.json. Nothing is changed."
        case .details: "Filled in from the app config. Check them; store IDs can wait."
        case .scripts: "Harbor runs release scripts that live in the repo, so CI can run them too."
        case .review: "One last look before Harbor adds the app."
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if step != .choose {
                Button("Back", systemImage: "chevron.left") { go(-1) }
                    .disabled(detecting)
                    .help("Go back a step")
            }
            Spacer()
            if !continueHint.isEmpty {
                Text(continueHint).font(.geist(.caption)).foregroundStyle(.secondary)
            }
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .help("Close without adding anything")
            if step == .review {
                Button { add() } label: { Label("Add App", systemImage: "checkmark").font(.geist(.body, .semibold)) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .help("Add \(detected.name) to Harbor\(willWriteScripts ? " and write its release scripts" : "")")
            } else {
                Button { go(1) } label: {
                    HStack(spacing: 5) { Text("Continue").font(.geist(.body, .semibold)); Image(systemName: "chevron.right") }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(!canContinue)
                .help(canContinue ? "Go to \(Step(rawValue: step.rawValue + 1)?.title.lowercased() ?? "the next step")" : continueHint)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var canContinue: Bool {
        switch step {
        case .choose: repoURL != nil && !detecting
        case .check: !detecting && blockers.isEmpty
        case .details: detailsProblems.isEmpty
        case .scripts, .review: true
        }
    }

    private var continueHint: String {
        switch step {
        case .choose: repoURL == nil ? "Choose a folder to continue" : ""
        case .check: detecting ? "Checking…" : blockers.isEmpty ? "" : "Fix the red items to continue"
        case .details: detailsProblems.first ?? ""
        case .scripts, .review: ""
        }
    }

    private func go(_ delta: Int) {
        guard let next = Step(rawValue: step.rawValue + delta) else { return }
        step = next
        if next.rawValue > reached.rawValue { reached = next }
    }

    // MARK: - Steps

    @ViewBuilder
    private var content: some View {
        switch step {
        case .choose: chooseStep
        case .check: checkStep
        case .details: detailsStep
        case .scripts: scriptsStep
        case .review: reviewStep
        }
    }

    private var chooseStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            Button { choosing = true } label: {
                VStack(spacing: 12) {
                    Image(systemName: repoURL == nil ? "folder.badge.plus" : "folder.fill")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(.tint)
                        .symbolEffect(.bounce, value: dropTargeted)
                    if let repoURL {
                        Text(repoURL.lastPathComponent).font(.geist(.title3, .semibold))
                        Text((repoURL.path as NSString).abbreviatingWithTildeInPath).font(.code(.caption)).foregroundStyle(.secondary)
                        Text("Click to choose a different folder").font(.geist(.caption)).foregroundStyle(.tertiary)
                    } else {
                        Text("Drop the app's folder here").font(.geist(.title3, .semibold))
                        Text("or click to choose it").font(.geist(.callout)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 200)
                .background(dropTargeted ? AnyShapeStyle(.tint.opacity(0.1)) : AnyShapeStyle(.quaternary.opacity(0.25)),
                            in: .rect(cornerRadius: Radius.xl, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.xl, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
                    .foregroundStyle(dropTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator)))
                .contentShape(.rect(cornerRadius: Radius.xl))
            }
            .buttonStyle(.plain)
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first(where: \.hasDirectoryPath) ?? urls.first else { return false }
                choose(url)
                return true
            } isTargeted: { dropTargeted = $0 }
            .help("Choose the folder with the app's package.json")

            VStack(alignment: .leading, spacing: 10) {
                Text("What Harbor looks for").font(.geist(.callout, .semibold))
                requirement("arrow.triangle.branch", "A git repository", "Releases are tagged vX.Y.Z and pushed.")
                requirement("shippingbox", "An Expo app", "package.json with expo, and app.json or app.config.ts.")
                requirement("cloud", "EAS (optional but expected)", "eas.json for build profiles; expo-updates for OTA.")
            }
            .surface(radius: Radius.large, padding: 16)
        }
    }

    private func requirement(_ systemImage: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.geist(.callout, .medium))
                Text(detail).font(.geist(.caption)).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Check

    private struct Check: Identifiable {
        let title: String
        let detail: String
        let tone: Tone
        var id: String { title }
    }

    private var checks: [Check] {
        let d = detected
        var list: [Check] = [
            d.hasPackageJSON
                ? Check(title: "package.json found", detail: "It's a JavaScript project.", tone: .success)
                : Check(title: "No package.json", detail: "This folder isn't a JavaScript app. Choose the app's root folder.", tone: .danger),
            d.isGitRepo
                ? Check(title: "Git repository", detail: "Releases tag versions and push from this checkout.", tone: .success)
                : Check(title: "Not a git repository", detail: "Releases tag and push versions, so they won't work until it's under git.", tone: .danger),
        ]
        if d.hasPackageJSON {
            list.append(d.hasExpo
                ? Check(title: "Expo is installed", detail: "Builds use eas build --local on this Mac.", tone: .success)
                : Check(title: "Expo isn't a dependency", detail: "Harbor ships Expo (React Native) apps.", tone: .danger))
        }
        if let error = d.configError {
            list.append(Check(title: "Couldn't read the app config", detail: "\(error) You can fill the details in by hand.", tone: .warning))
        } else {
            let ids = [d.iosBundleID, d.androidPackage].filter { !$0.isEmpty }.joined(separator: " · ")
            list.append(Check(title: "App config read", detail: "\(d.name)\(ids.isEmpty ? "" : " · \(ids)")", tone: .success))
        }
        list.append(d.hasEASJSON
            ? Check(title: "eas.json found", detail: "Build profiles and update channels come from it.", tone: .success)
            : Check(title: "No eas.json", detail: "Run `eas build:configure` in the repo so builds have a profile.", tone: .warning))
        list.append(d.scripts.usesUpdates
            ? Check(title: "Uses EAS Update", detail: "OTA updates are available for this app.", tone: .success)
            : Check(title: "No EAS Update", detail: "Store releases only. The OTA tab stays off until expo-updates is set up.", tone: .info))
        let missing = d.scripts.missingScripts.count
        if missing == 0 && d.scripts.usesUpdates {
            list.append(Check(title: "Release scripts present", detail: "scripts/status.sh, release.sh, ota.sh and friends are in the repo.", tone: .success))
        } else if d.scripts.usesUpdates {
            list.append(Check(title: "\(d.scripts.missing.count) release file\(d.scripts.missing.count == 1 ? "" : "s") to add",
                              detail: "Harbor writes them in step 4, configured from this repo.", tone: .info))
        } else if !d.warnings.filter({ $0.hasPrefix("scripts/") }).isEmpty {
            list.append(Check(title: "Release scripts missing", detail: d.warnings.filter { $0.hasPrefix("scripts/") }.joined(separator: " "), tone: .warning))
        }
        return list
    }

    private var blockers: [Check] { detecting ? [] : checks.filter { $0.tone == .danger && $0.title == "No package.json" } }

    private var checkStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            if detecting {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Reading \(repoURL?.lastPathComponent ?? "the repo")…").font(.geist(.callout, .semibold))
                        Text("Running npx expo config and looking at eas.json. This takes a few seconds.")
                            .font(.geist(.caption)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .surface(radius: Radius.medium, padding: 14)
            } else {
                let problems = checks.filter { $0.tone == .danger }.count
                let notes = checks.filter { $0.tone == .warning }.count
                if !blockers.isEmpty {
                    Notice(.danger, "This folder can't be added", message: "Choose the folder that holds the app's package.json.") {
                        Button("Choose Another Folder…") { choosing = true }.controlSize(.small).padding(.top, 4)
                    }
                } else if problems > 0 {
                    Notice(.danger, "\(problems) problem\(problems == 1 ? "" : "s") to fix",
                           message: "You can still add the app, but the red items stop releases from working.")
                } else if notes > 0 {
                    Notice(.warning, "Ready, with \(notes) thing\(notes == 1 ? "" : "s") to note", message: "Nothing here stops you adding the app.")
                } else {
                    Notice(.success, "Everything looks good", message: "Harbor has what it needs from this repo.")
                }

                VStack(spacing: 0) {
                    ForEach(Array(checks.enumerated()), id: \.element.id) { index, check in
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: check.tone.symbol)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(check.tone.color)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(check.title).font(.geist(.callout, .semibold))
                                    .foregroundStyle(check.tone == .danger ? AnyShapeStyle(check.tone.color) : AnyShapeStyle(.primary))
                                Text(check.detail).font(.geist(.caption)).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                        if index < checks.count - 1 { Divider().padding(.leading, 46) }
                    }
                }
                .surface(radius: Radius.large, padding: 0)

                HStack {
                    Spacer()
                    Button("Check Again", systemImage: "arrow.clockwise") { if let repoURL { detect(repoURL) } }
                        .controlSize(.small)
                        .help("Read the repo again, e.g. after fixing something in it")
                }
            }
        }
    }

    // MARK: Details

    private var detailsProblems: [String] {
        var problems: [String] = []
        if detected.name.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Give the app a name") }
        if !detected.ios && !detected.android { problems.append("Pick at least one platform") }
        if detected.ios, Self.bundleIDError(detected.iosBundleID) != nil { problems.append("Fix the iOS bundle ID") }
        if detected.android, Self.packageError(detected.androidPackage) != nil { problems.append("Fix the Android package") }
        if Self.ascIDError(detected.ascAppID) != nil { problems.append("Fix the App Store Connect app ID") }
        return problems
    }

    static func bundleIDError(_ value: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return nil }
        return v.wholeMatch(of: /[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/) == nil ? "Use reverse-DNS, like com.company.app" : nil
    }

    static func packageError(_ value: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return nil }
        return v.wholeMatch(of: /[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+/) == nil
            ? "Letters, digits and _ in dot-separated parts, like com.company.app" : nil
    }

    static func ascIDError(_ value: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return nil }
        return v.allSatisfy(\.isNumber) ? nil : "Only digits: it's the Apple ID in App Store Connect → App Information"
    }

    private var detailsStep: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                iconPreview
                VStack(alignment: .leading, spacing: 6) {
                    FieldLabel("Name", help: "How the app shows in Harbor")
                    TextField("Name", text: $detected.name, prompt: Text("My App"))
                        .textFieldStyle(.roundedBorder)
                        .font(.geist(.title3, .medium))
                        .labelsHidden()
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                FieldLabel("Platforms", help: "Where this app ships")
                HStack(spacing: 12) {
                    PlatformCard(title: "iOS", detail: "App Store and TestFlight", systemImage: "apple.logo", on: $detected.ios)
                    PlatformCard(title: "Android", detail: "Google Play tracks", systemImage: "smartphone", on: $detected.android)
                }
                if !detected.ios && !detected.android {
                    FieldError("Pick at least one platform.")
                }
            }

            if detected.ios {
                ValidatedField(title: "iOS bundle ID", text: $detected.iosBundleID, prompt: "com.company.app", mono: true,
                               help: "From ios.bundleIdentifier in the app config.", error: Self.bundleIDError(detected.iosBundleID))
                ValidatedField(title: "App Store Connect app ID", text: $detected.ascAppID, prompt: "e.g. 6740001569  (optional)", mono: true,
                               help: "Lets Harbor read what's live on the App Store. Find it in App Store Connect → App Information → Apple ID.",
                               error: Self.ascIDError(detected.ascAppID))
            }
            if detected.android {
                ValidatedField(title: "Android package", text: $detected.androidPackage, prompt: "com.company.app", mono: true,
                               help: "From android.package in the app config.", error: Self.packageError(detected.androidPackage))
            }
        }
    }

    @ViewBuilder
    private var iconPreview: some View {
        let shape = RoundedRectangle(cornerRadius: 56 * 0.225, style: .continuous)
        if let repoURL, !detected.iconPath.isEmpty, let image = IconCache.shared.image(at: repoURL.appending(path: detected.iconPath)) {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: 56, height: 56).clipShape(shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
                .help("The app's icon, from its config")
        } else {
            IconBadge(systemImage: "app.dashed", tone: .neutral, size: 56).help("No icon found in the app config")
        }
    }

    // MARK: Scripts

    private var willWriteScripts: Bool { writeScripts && detected.scripts.usesUpdates && !detected.scripts.missing.isEmpty }

    private var scriptsStep: some View {
        let plan = detected.scripts
        return VStack(alignment: .leading, spacing: 16) {
            if !plan.usesUpdates {
                Notice(.info, "No scripts to write for this app",
                       message: "Harbor writes its release scripts into apps that use EAS Update. This one doesn't, so add scripts/status.sh, release.sh and ota.sh yourself, or set up expo-updates and add it again.")
            } else if plan.missing.isEmpty {
                Notice(.success, "The release scripts are already in the repo", message: "Nothing to write. Harbor uses them as they are.")
            } else {
                Toggle(isOn: $writeScripts) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Add Harbor's release scripts to the repo").font(.geist(.callout, .semibold))
                        Text("Only missing files are written. /build/ and /.worktrees/ go in .gitignore. Nothing is committed.")
                            .font(.geist(.caption)).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .surface(radius: Radius.medium, padding: 14)
                .help("Turn off to add the app without touching the repo")

                if writeScripts {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Files to add").font(.geist(.caption, .semibold)).foregroundStyle(.secondary)
                        ForEach(plan.missing, id: \.self) { path in
                            HStack(spacing: 8) {
                                Image(systemName: path.hasSuffix(".sh") ? "terminal" : "doc.text").foregroundStyle(.tint).frame(width: 16)
                                Text(path).font(.code(.callout))
                                Spacer()
                                Chip(text: "new", tone: .success)
                            }
                        }
                    }
                    .surface(radius: Radius.medium, padding: 14)

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Configured from this repo").font(.geist(.caption, .semibold)).foregroundStyle(.secondary)
                        LabeledRow("Branch flow", help: "Work lands on the dev branch; Promote moves it to the base branch for OTAs") {
                            HStack(spacing: 6) {
                                Chip(text: plan.settings.devBranch, systemImage: "arrow.triangle.branch", tone: .accent, mono: true)
                                Image(systemName: "arrow.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.tertiary)
                                Chip(text: plan.settings.baseBranch, systemImage: "arrow.triangle.branch", tone: .success, mono: true)
                            }
                        }
                        LabeledRow("OTA channels", help: "From eas.json") {
                            HStack(spacing: 4) { ForEach(plan.settings.channels, id: \.self) { Chip(text: $0, systemImage: "bolt", mono: true) } }
                        }
                        LabeledRow("Build profile", help: "The eas.json profile store builds use") {
                            Chip(text: plan.settings.buildProfile, systemImage: "hammer", mono: true)
                        }
                    }
                    .surface(radius: Radius.medium, padding: 14)
                    Text("To change these later, edit scripts/harbor.env in the repo.").font(.geist(.caption)).foregroundStyle(.secondary)
                }
            }
            ForEach(plan.notes, id: \.self) { Notice(.info, $0) }
        }
    }

    // MARK: Review

    private var reviewStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let addError {
                Notice(.danger, "Couldn't add the app", message: addError)
            }
            HStack(spacing: 14) {
                iconPreview
                VStack(alignment: .leading, spacing: 5) {
                    Text(detected.name).font(.geist(.title2))
                    Text((repoURL?.path as NSString?)?.abbreviatingWithTildeInPath ?? "").font(.code(.caption)).foregroundStyle(.secondary)
                    PlatformBadges(ios: detected.ios, android: detected.android)
                }
                Spacer()
            }
            .surface(radius: Radius.large, padding: 16)

            VStack(alignment: .leading, spacing: 8) {
                if detected.ios {
                    InfoRow(title: "iOS bundle ID") { Text(detected.iosBundleID.isEmpty ? "—" : detected.iosBundleID).font(.code(.callout)) }
                    InfoRow(title: "App Store Connect app ID") { Text(detected.ascAppID.isEmpty ? "Not set (add later)" : detected.ascAppID).font(.code(.callout)) }
                }
                if detected.android {
                    InfoRow(title: "Android package") { Text(detected.androidPackage.isEmpty ? "—" : detected.androidPackage).font(.code(.callout)) }
                }
                InfoRow(title: "Release scripts") {
                    Text(willWriteScripts ? "Add \(detected.scripts.missing.count) file\(detected.scripts.missing.count == 1 ? "" : "s")"
                         : detected.scripts.usesUpdates && detected.scripts.missing.isEmpty ? "Already in the repo" : "Not written")
                }
            }
            .surface(radius: Radius.large, padding: 16)

            VStack(alignment: .leading, spacing: 10) {
                Text("After you add it").font(.geist(.callout, .semibold))
                nextStep("arrow.clockwise", "Harbor reads its status", "Versions, git, EAS builds and OTA channels.")
                nextStep("key.horizontal", "Connect the stores", "Settings tab: import the App Store Connect key and Play service account.")
                nextStep("shippingbox", "Release or ship an OTA", "Every action runs a dry-run preview before it can run for real.")
            }
            .surface(radius: Radius.large, padding: 16)
        }
    }

    private func nextStep(_ systemImage: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            IconBadge(systemImage: systemImage, tone: .accent, size: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.geist(.callout, .medium))
                Text(detail).font(.geist(.caption)).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Actions

    private func choose(_ url: URL) {
        repoURL = url
        addError = nil
        step = .check
        reached = .check
        detect(url)
    }

    private func detect(_ url: URL) {
        detecting = true
        Task {
            let result = await ProjectDetector.detect(repoPath: url.path)
            withAnimation(.smooth) {
                detected = result
                detecting = false
            }
        }
    }

    private func add() {
        guard let repoURL else { return }
        if willWriteScripts {
            do {
                try RepoScripts.install(detected.scripts, repoPath: repoURL.path)
            } catch {
                addError = "Couldn't write the scripts: \(error.localizedDescription)"
                model.toasts.show(.danger, "Couldn't write the release scripts", message: error.localizedDescription)
                return
            }
        }
        let project = Project(name: detected.name.trimmingCharacters(in: .whitespaces), repoPath: repoURL.path,
                              iosBundleID: detected.iosBundleID.trimmingCharacters(in: .whitespaces),
                              androidPackage: detected.androidPackage.trimmingCharacters(in: .whitespaces),
                              ascAppID: detected.ascAppID.trimmingCharacters(in: .whitespaces),
                              supportsIOS: detected.ios, supportsAndroid: detected.android,
                              policyKey: detected.slug.isEmpty ? "" : "update_policy_\(detected.slug.replacingOccurrences(of: "-", with: "_"))")
        project.iconPath = detected.iconPath
        model.addProject(project)
        dismiss()
    }
}

// MARK: - Form pieces

/// A field title with an (i) that explains it on hover.
struct FieldLabel: View {
    let title: String
    var help: String?

    init(_ title: String, help: String? = nil) {
        self.title = title
        self.help = help
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.geist(.caption, .semibold)).foregroundStyle(.secondary)
            if let help {
                Image(systemName: "info.circle").font(.system(size: 10)).foregroundStyle(.tertiary).help(help)
            }
        }
    }
}

struct FieldError: View {
    let message: String
    init(_ message: String) { self.message = message }

    var body: some View {
        Label(message, systemImage: "exclamationmark.circle.fill")
            .font(.geist(.caption, .medium))
            .foregroundStyle(Tone.danger.color)
            .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

/// A text field that shows a red message under itself when the value is wrong.
struct ValidatedField: View {
    let title: String
    @Binding var text: String
    var prompt: String = ""
    var mono = false
    var help: String?
    var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FieldLabel(title)
            TextField(title, text: $text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .font(mono ? .code(.body) : .geist(.body))
                .labelsHidden()
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(error == nil ? .clear : Tone.danger.color.opacity(0.8), lineWidth: 1))
            if let error {
                FieldError(error)
            } else if let help {
                Text(help).font(.geist(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(.smooth(duration: 0.2), value: error)
    }
}

/// A big on/off card for a platform.
struct PlatformCard: View {
    let title: String
    let detail: String
    let systemImage: String
    @Binding var on: Bool
    @State private var hovering = false

    var body: some View {
        Button { withAnimation(.smooth(duration: 0.2)) { on.toggle() } } label: {
            HStack(spacing: 12) {
                IconBadge(systemImage: systemImage, tone: on ? .accent : .neutral, size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.geist(.callout, .semibold))
                    Text(detail).font(.geist(.caption)).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            }
            .padding(12)
            .background(on ? AnyShapeStyle(.tint.opacity(0.08)) : AnyShapeStyle(.quaternary.opacity(hovering ? 0.5 : 0.25)),
                        in: .rect(cornerRadius: Radius.medium, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                .strokeBorder(on ? AnyShapeStyle(.tint.opacity(0.5)) : AnyShapeStyle(.separator.opacity(0.6)), lineWidth: on ? 1 : 0.5))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(on ? "Click to leave \(title) out" : "Click to include \(title)")
    }
}

/// A label on the left and content on the right, with a hover explanation.
struct LabeledRow<Content: View>: View {
    let title: String
    var help: String?
    @ViewBuilder var content: Content

    init(_ title: String, help: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.help = help
        self.content = content()
    }

    var body: some View {
        HStack {
            FieldLabel(title, help: help)
            Spacer()
            content
        }
    }
}
