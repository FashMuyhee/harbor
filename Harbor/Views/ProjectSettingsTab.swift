import SwiftUI
import UniformTypeIdentifiers

struct ProjectSettingsTab: View {
    @Environment(AppModel.self) private var model
    @Bindable var project: Project

    @State private var ascKeyID = ""
    @State private var ascIssuerID = ""
    @State private var hasP8 = false
    @State private var playEmail: String?
    /// Kept separate from `showImporter`: the importer clears its isPresented
    /// binding before calling the completion handler, which still needs the kind.
    @State private var importKind: ImportKind = .p8
    @State private var showImporter = false
    @State private var confirmRemove = false
    /// A Keychain secret waiting for the user to confirm its removal.
    @State private var pendingSecretRemoval: Secret?

    enum ImportKind { case p8, play }

    var body: some View {
        Form {
            Section {
                setupChecklist
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            Section {
                TextField("Name", text: $project.name)
                LabeledContent("Repo") { CopyableText(text: project.displayPath, label: "Path copied") }
                Toggle("iOS", isOn: $project.supportsIOS)
                Toggle("Android", isOn: $project.supportsAndroid)
                fieldWithError(TextField("iOS bundle ID", text: $project.iosBundleID), AddProjectSheet.bundleIDError(project.iosBundleID))
                fieldWithError(TextField("Android package", text: $project.androidPackage), AddProjectSheet.packageError(project.androidPackage))
                fieldWithError(TextField("App Store Connect app ID", text: $project.ascAppID, prompt: Text("e.g. 6740001569")),
                               AddProjectSheet.ascIDError(project.ascAppID))
                TextField("Update-policy key", text: $project.policyKey, prompt: Text("Remote Config parameter (Phase 7)"))
                    .help("The Firebase Remote Config parameter holding this app's update policy")
            } header: {
                FormHeader(title: "App", systemImage: "app.badge", subtitle: "Changes save as you type")
            }

            Section {
                TextField("Key ID", text: $ascKeyID)
                TextField("Issuer ID", text: $ascIssuerID)
                LabeledContent("Private key (.p8)") {
                    HStack {
                        keyState(hasP8 ? "Stored in Keychain" : "Not set", set: hasP8)
                        Button("Import…", systemImage: "square.and.arrow.down") { importKind = .p8; showImporter = true }
                            .help("Choose the AuthKey_XXXX.p8 file you downloaded from App Store Connect")
                        if hasP8 {
                            IconButton("Remove", systemImage: "trash", help: "Delete the .p8 key from the Keychain", tone: .danger) {
                                pendingSecretRemoval = .ascPrivateKey
                            }
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("Save Key IDs", systemImage: "checkmark") { saveASCIDs() }
                        .disabled(ascKeyID.isEmpty && ascIssuerID.isEmpty)
                        .help("Store the key ID and issuer ID in the Keychain")
                }
            } header: {
                FormHeader(title: "App Store Connect API key", systemImage: "apple.logo", subtitle: "For App Store data, uploads and review submissions",
                           tone: ascConnected ? .success : .accent)
            } footer: {
                Text("Used to read live App Store data and passed to eas submit. Create one under Users and Access → Integrations (App Manager role).")
            }

            Section {
                LabeledContent("Service account") {
                    HStack {
                        keyState(playEmail ?? "Not set", set: playEmail != nil)
                        Button("Import JSON…", systemImage: "square.and.arrow.down") { importKind = .play; showImporter = true }
                            .help("Choose the service account's JSON key file from Google Cloud")
                        if playEmail != nil {
                            IconButton("Remove", systemImage: "trash", help: "Delete the service account from the Keychain", tone: .danger) {
                                pendingSecretRemoval = .playServiceAccount
                            }
                        }
                    }
                }
            } header: {
                FormHeader(title: "Google Play service account", systemImage: "smartphone", subtitle: "For Play tracks, uploads and promotion",
                           tone: playEmail != nil ? .success : .accent)
            } footer: {
                Text("Stored in the Keychain. Jobs get it as a 0600 temp file that's deleted when the job ends.")
            }

            ProjectScriptsSection(repoPath: project.repoPath)

            Section {
                Button("Remove Project…", systemImage: "trash", role: .destructive) { confirmRemove = true }
                    .help("Remove \(project.name) from Harbor and delete its keys")
            } header: {
                FormHeader(title: "Danger zone", systemImage: "exclamationmark.triangle", tone: .danger)
            } footer: {
                Text("Removes it from Harbor and deletes its keys from the Keychain. The repo isn't touched.")
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: loadSecrets)
        .onChange(of: project.ascAppID) { Task { await model.store.refresh(project.ref) } }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: importKind == .play ? [.json] : [.data, .item]) { result in
            handleImport(result)
        }
        .alert("Remove \(project.name) from Harbor?", isPresented: $confirmRemove) {
            Button("Remove Project", role: .destructive) { model.removeProject(project) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its App Store Connect and Google Play keys are deleted from the Keychain. The repo at \(project.displayPath) isn't touched, and you can add it again later.")
        }
        .alert(pendingSecretRemoval == .ascPrivateKey ? "Remove the App Store Connect key?" : "Remove the Play service account?",
               isPresented: Binding(get: { pendingSecretRemoval != nil }, set: { if !$0 { pendingSecretRemoval = nil } })) {
            Button("Remove", role: .destructive) {
                if let secret = pendingSecretRemoval { remove(secret) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It's deleted from the Keychain. Store data and submits for \(project.name) stop working until you import it again.")
        }
    }

    private var ascConnected: Bool { hasP8 && !ascKeyID.isEmpty && !ascIssuerID.isEmpty }

    /// What's set up for this app, and what's left, at the top of Settings.
    private var setupChecklist: some View {
        let items: [(String, String, Bool)] = [
            ("App details", "Name and store IDs", !project.name.isEmpty && (!project.supportsIOS || !project.iosBundleID.isEmpty)
                && (!project.supportsAndroid || !project.androidPackage.isEmpty)),
            ("App Store", project.supportsIOS ? (ascConnected ? "Key connected" : "Add the API key below") : "Not used", !project.supportsIOS || ascConnected),
            ("Google Play", project.supportsAndroid ? (playEmail != nil ? "Service account connected" : "Import the JSON below") : "Not used",
             !project.supportsAndroid || playEmail != nil),
            ("Release scripts", project.hasScript("release.sh") && project.hasScript("status.sh") ? "In the repo" : "Add them below",
             project.hasScript("release.sh") && project.hasScript("status.sh")),
        ]
        let done = items.filter(\.2).count
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(done == items.count ? "All set up" : "Setup: \(done) of \(items.count) done").font(.geist(.headline))
                Spacer()
                ProgressView(value: Double(done), total: Double(items.count))
                    .frame(width: 120)
                    .tint(done == items.count ? Tone.success.color : .accentColor)
            }
            HStack(spacing: 10) {
                ForEach(items, id: \.0) { item in
                    HStack(spacing: 8) {
                        Image(systemName: item.2 ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(item.2 ? Tone.success.color : Tone.warning.color)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(item.0).font(.geist(.callout, .medium))
                            Text(item.1).font(.geist(.caption)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .surface(radius: Radius.medium, padding: 14)
    }

    private func keyState(_ text: String, set: Bool) -> some View {
        Label(text, systemImage: set ? "checkmark.seal.fill" : "key.horizontal")
            .foregroundStyle(set ? Tone.success.color : .secondary)
            .lineLimit(1)
    }

    @ViewBuilder
    private func fieldWithError(_ field: some View, _ error: String?) -> some View {
        field
        if let error { FieldError(error) }
    }

    private func loadSecrets() {
        ascKeyID = Secret.ascKeyID.read(project.id) ?? ""
        ascIssuerID = Secret.ascIssuerID.read(project.id) ?? ""
        hasP8 = Secret.ascPrivateKey.read(project.id) != nil
        playEmail = PlayServiceAccount.load(project.id)?.client_email
    }

    private func saveASCIDs() {
        do {
            try Secret.ascKeyID.write(ascKeyID.trimmingCharacters(in: .whitespaces), project.id)
            try Secret.ascIssuerID.write(ascIssuerID.trimmingCharacters(in: .whitespaces), project.id)
            model.toasts.show(.success, "Key IDs saved", message: "Stored in the Keychain. Refreshing App Store data…")
            Task { await model.store.refresh(project.ref) }
        } catch {
            model.toasts.error("Couldn't save the key IDs", error)
        }
    }

    private func remove(_ secret: Secret) {
        do {
            try secret.write(nil, project.id)
            model.toasts.show(.neutral, secret == .ascPrivateKey ? "App Store Connect key removed" : "Play service account removed",
                              message: "Deleted from the Keychain.")
        } catch {
            model.toasts.error("Couldn't remove it from the Keychain", error)
        }
        loadSecrets()
    }

    private func handleImport(_ result: Result<URL, Error>) {
        let kind = importKind
        do {
            let url = try result.get()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let text = try String(contentsOf: url, encoding: .utf8)
            switch kind {
            case .p8:
                guard text.contains("BEGIN PRIVATE KEY") else { throw HarborError("That isn't a .p8 private key.") }
                _ = try JWT.es256(keyID: "check", claims: [:], p8PEM: text)
                try Secret.ascPrivateKey.write(text, project.id)
                // Apple names the file AuthKey_<KEYID>.p8.
                let name = url.deletingPathExtension().lastPathComponent
                if ascKeyID.isEmpty, name.hasPrefix("AuthKey_") {
                    ascKeyID = String(name.dropFirst("AuthKey_".count))
                    try Secret.ascKeyID.write(ascKeyID, project.id)
                }
                model.toasts.show(.success, "App Store Connect key imported", message: "Stored in the Keychain. You can delete the downloaded .p8 now.")
            case .play:
                let account = try PlayServiceAccount.parse(text)
                _ = try JWT.rs256(claims: ["check": true], privateKeyPEM: account.private_key)
                try Secret.playServiceAccount.write(text, project.id)
                model.toasts.show(.success, "Play service account imported", message: account.client_email)
            }
            loadSecrets()
            Task { await model.store.refresh(project.ref) }
        } catch {
            model.toasts.error(kind == .p8 ? "Couldn't import the .p8 key" : "Couldn't import the service account", error)
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Shell.preludeKey) private var prelude = Shell.defaultPrelude
    @AppStorage(ClaudeCLI.modelKey) private var claudeModel = ""
    @State private var claudeStatus: ClaudeCLI.Status?
    @State private var checkingClaude = false
    @State private var expoToken = ""
    @State private var hasToken = false
    @State private var confirmTokenRemoval = false
    @State private var shellOutput = ""
    @State private var checking = false

    var body: some View {
        Form {
            Section {
                SecureField("EXPO_TOKEN", text: $expoToken, prompt: Text(hasToken ? "Stored in Keychain" : "Optional"))
                HStack {
                    Spacer()
                    if hasToken {
                        Button("Remove…", role: .destructive) { confirmTokenRemoval = true }
                    }
                    Button("Save", systemImage: "checkmark") {
                        do {
                            try Keychain.write(Data(expoToken.utf8), account: Secret.expoTokenAccount)
                            model.toasts.show(.success, "Expo token saved", message: "Stored in the Keychain.")
                        } catch {
                            model.toasts.error("Couldn't save the Expo token", error)
                        }
                        expoToken = ""
                        hasToken = Secret.expoToken != nil
                    }
                    .disabled(expoToken.isEmpty)
                    .help("Store the token in the Keychain")
                }
            } header: {
                FormHeader(title: "Expo", systemImage: "cloud", subtitle: "How eas-cli signs in")
            } footer: {
                Text("Without a token, eas-cli uses the account you're logged into in the terminal.")
            }

            Section {
                LabeledContent("Status") {
                    HStack {
                        if checkingClaude {
                            ProgressView().controlSize(.small)
                        } else if let claudeStatus {
                            Image(systemName: claudeStatus.signedIn == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(claudeStatus.signedIn == true ? Tone.success.color : Tone.warning.color)
                            Text(claudeStatus.message).lineLimit(3)
                        } else {
                            Text("Not checked").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Check") { checkClaude() }.disabled(checkingClaude)
                            .help("Look for the claude CLI and whether it's signed in")
                    }
                }
                if let path = claudeStatus?.path {
                    LabeledContent("CLI", value: "\(path)\(claudeStatus?.version.map { " · \($0)" } ?? "")")
                        .font(.geist(.caption))
                }
                Picker("Model", selection: $claudeModel) {
                    Text("Account default").tag("")
                    Text("Claude Opus 5.5").tag("claude-opus-5-5")
                    Text("Claude Sonnet 5.5 (faster)").tag("claude-sonnet-5-5")
                }
                if claudeStatus?.signedIn != true {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("One-time setup in Terminal:").font(.geist(.caption, .semibold))
                        Text("npm install -g @anthropic-ai/claude-code").font(.code(.caption)).textSelection(.enabled)
                        Text("claude   → then type /login and choose your Claude account").font(.code(.caption)).textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                FormHeader(title: "Claude", systemImage: "sparkles", subtitle: "Optional OTA reviews")
            } footer: {
                Text("OTA reviews run Claude Code on this Mac in headless mode with your Claude subscription. No API key; no tools, so it only sees the changes Harbor sends.")
            }

            Section {
                TextEditor(text: $prelude)
                    .font(.code(.caption))
                    .frame(height: 54)
                HStack {
                    Spacer()
                    Button("Reset to Default") { prelude = Shell.defaultPrelude }
                        .disabled(prelude == Shell.defaultPrelude)
                }
            } header: {
                FormHeader(title: "Shell prelude", systemImage: "chevron.left.forwardslash.chevron.right", subtitle: "Runs before every script")
            } footer: {
                Text("Runs before every script, e.g. to load a Node version manager that ~/.zprofile doesn't set up.")
            }

            Section {
                Button(checking ? "Checking…" : "Check Login Shell", systemImage: "stethoscope") { checkShell() }.disabled(checking)
                    .help("Show where node, eas, pod, fastlane and java resolve from")
                if !shellOutput.isEmpty {
                    Text(shellOutput).font(.code(.caption)).textSelection(.enabled)
                }
            } header: {
                FormHeader(title: "Scripts run with /bin/zsh -lc", systemImage: "terminal", subtitle: "Check your tools resolve outside Terminal")
            } footer: {
                Text("GUI apps don't inherit your terminal's PATH. Tools must resolve from ~/.zprofile, not only ~/.zshrc.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 600)
        .overlay { ToastHost(center: model.toasts) }
        .onAppear { hasToken = Secret.expoToken != nil }
        .alert("Remove the Expo token?", isPresented: $confirmTokenRemoval) {
            Button("Remove", role: .destructive) {
                Keychain.delete(Secret.expoTokenAccount)
                hasToken = false
                model.toasts.show(.neutral, "Expo token removed")
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Jobs then use the eas-cli login on this Mac, if there is one.")
        }
    }

    private func checkClaude() {
        checkingClaude = true
        Task {
            claudeStatus = await ClaudeCLI.status()
            checkingClaude = false
        }
    }

    private func checkShell() {
        checking = true
        Task {
            let command = "for t in node npx eas jq git pod fastlane java; do printf '%-9s %s\\n' $t \"$(command -v $t || echo MISSING)\"; done; echo \"ANDROID_HOME=${ANDROID_HOME:-unset}\""
            if let out = try? await ScriptProcess.capture(command: command, directory: NSHomeDirectory(), environment: JobEnvironment.base()) {
                shellOutput = out.stdout + (out.stderr.isEmpty ? "" : "\n" + out.stderr)
            }
            checking = false
        }
    }
}

/// Harbor's release scripts in an existing project's repo: add the missing
/// ones, or replace all six with the version bundled in this Harbor.
struct ProjectScriptsSection: View {
    @Environment(AppModel.self) private var model
    let repoPath: String
    @State private var plan: RepoScripts.Plan?
    @State private var confirmReplace = false
    @State private var result: String?

    var body: some View {
        Section {
            if let plan {
                let present = RepoScripts.files.count - plan.missingScripts.count
                LabeledContent("Scripts") {
                    Label("\(present) of \(RepoScripts.files.count) in the repo",
                          systemImage: present == RepoScripts.files.count ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(present == RepoScripts.files.count ? Tone.success.color : Tone.warning.color)
                }
                if !plan.missing.isEmpty {
                    Text(plan.missing.joined(separator: "\n")).font(.code(.caption)).foregroundStyle(.secondary)
                }
                ForEach(plan.notes, id: \.self) { Label($0, systemImage: "info.circle").font(.geist(.caption)).foregroundStyle(.secondary) }
                if let result { Text(result).font(.geist(.caption)).foregroundStyle(.secondary) }
                HStack {
                    Spacer()
                    Button("Replace Scripts…", systemImage: "arrow.triangle.2.circlepath") { confirmReplace = true }
                        .help("Overwrite the release scripts with the version bundled in this Harbor")
                    Button("Add Missing", systemImage: "plus") { install(replace: false) }.disabled(plan.missing.isEmpty)
                        .buttonStyle(.borderedProminent)
                        .help(plan.missing.isEmpty ? "Nothing is missing" : "Write the missing files, configured from this repo")
                }
            } else {
                ProgressView("Checking the repo…").controlSize(.small)
            }
        } header: {
            FormHeader(title: "Release scripts", systemImage: "doc.badge.gearshape", subtitle: "The scripts Harbor runs in the repo")
        } footer: {
            Text("Harbor runs scripts/status.sh, release.sh, ota.sh, ota-context.sh, native-check.sh and promote.sh in the repo. Adding a missing script also updates scripts/lib/harbor-common.sh. Per-repo settings live in scripts/harbor.env. Nothing is committed.")
        }
        .task(id: repoPath) { await reload() }
        .alert("Replace the scripts in this repo?", isPresented: $confirmReplace) {
            Button("Replace", role: .destructive) { install(replace: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The release scripts under scripts/ are overwritten with Harbor's version; local edits to them are lost unless committed. scripts/harbor.env and app.version.json are kept.")
        }
    }

    private func reload() async {
        plan = await ProjectDetector.detect(repoPath: repoPath).scripts
    }

    private func install(replace: Bool) {
        guard let plan else { return }
        do {
            let written = try RepoScripts.install(plan, repoPath: repoPath, replaceScripts: replace)
            result = written.isEmpty ? "Nothing to write." : "Wrote \(written.joined(separator: ", ")). Review and commit them."
            model.toasts.show(.success, written.isEmpty ? "Nothing to write" : "Wrote \(written.count) file\(written.count == 1 ? "" : "s")",
                              message: written.isEmpty ? nil : "Review and commit them in the repo.")
        } catch {
            result = nil
            model.toasts.error("Couldn't write the scripts", error)
        }
        Task { await reload() }
    }
}
