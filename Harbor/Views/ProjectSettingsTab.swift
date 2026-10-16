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
    @State private var message: String?
    @State private var confirmRemove = false
    /// A Keychain secret waiting for the user to confirm its removal.
    @State private var pendingSecretRemoval: Secret?

    enum ImportKind { case p8, play }

    var body: some View {
        Form {
            Section("App") {
                TextField("Name", text: $project.name)
                LabeledContent("Repo", value: project.displayPath)
                Toggle("iOS", isOn: $project.supportsIOS)
                Toggle("Android", isOn: $project.supportsAndroid)
                TextField("iOS bundle ID", text: $project.iosBundleID)
                TextField("Android package", text: $project.androidPackage)
                TextField("App Store Connect app ID", text: $project.ascAppID, prompt: Text("e.g. 6740001569"))
                TextField("Update-policy key", text: $project.policyKey, prompt: Text("Remote Config parameter (Phase 7)"))
            }

            Section {
                TextField("Key ID", text: $ascKeyID)
                TextField("Issuer ID", text: $ascIssuerID)
                LabeledContent("Private key (.p8)") {
                    HStack {
                        Text(hasP8 ? "Stored in Keychain" : "Not set").foregroundStyle(hasP8 ? Color.green : Color.secondary)
                        Button("Import…") { importKind = .p8; showImporter = true }
                        if hasP8 { Button("Remove…", role: .destructive) { pendingSecretRemoval = .ascPrivateKey } }
                    }
                }
                HStack {
                    Spacer()
                    Button("Save Key IDs") { saveASCIDs() }
                }
            } header: {
                Text("App Store Connect API key")
            } footer: {
                Text("Used to read live App Store data and passed to eas submit. Create one under Users and Access → Integrations (App Manager role).")
            }

            Section {
                LabeledContent("Service account") {
                    HStack {
                        Text(playEmail ?? "Not set").foregroundStyle(playEmail == nil ? Color.secondary : Color.green).lineLimit(1)
                        Button("Import JSON…") { importKind = .play; showImporter = true }
                        if playEmail != nil { Button("Remove…", role: .destructive) { pendingSecretRemoval = .playServiceAccount } }
                    }
                }
            } header: {
                Text("Google Play service account")
            } footer: {
                Text("Stored in the Keychain. Jobs get it as a 0600 temp file that's deleted when the job ends.")
            }

            ProjectScriptsSection(repoPath: project.repoPath)

            if let message {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }

            Section {
                Button("Remove Project…", role: .destructive) { confirmRemove = true }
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
            message = "Saved."
            Task { await model.store.refresh(project.ref) }
        } catch {
            message = error.localizedDescription
        }
    }

    private func remove(_ secret: Secret) {
        try? secret.write(nil, project.id)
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
                message = "Imported the .p8 key. You can delete the downloaded file now."
            case .play:
                let account = try PlayServiceAccount.parse(text)
                _ = try JWT.rs256(claims: ["check": true], privateKeyPEM: account.private_key)
                try Secret.playServiceAccount.write(text, project.id)
                message = "Imported \(account.client_email)."
            }
            loadSecrets()
            Task { await model.store.refresh(project.ref) }
        } catch {
            message = error.localizedDescription
        }
    }
}

struct AddProjectSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var repoURL: URL?
    @State private var choosing = true
    @State private var detecting = false
    @State private var detected = DetectedProject()
    @State private var writeScripts = true
    @State private var addError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    LabeledContent("Repo") {
                        HStack {
                            Text(repoURL.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "None").lineLimit(1).truncationMode(.middle)
                            Button("Choose…") { choosing = true }
                        }
                    }
                }
                if detecting {
                    ProgressView("Reading app config (npx expo config)…").controlSize(.small)
                } else if repoURL != nil {
                    Section("Detected (editable)") {
                        TextField("Name", text: $detected.name)
                        Toggle("iOS", isOn: $detected.ios)
                        Toggle("Android", isOn: $detected.android)
                        TextField("iOS bundle ID", text: $detected.iosBundleID)
                        TextField("Android package", text: $detected.androidPackage)
                        TextField("App Store Connect app ID", text: $detected.ascAppID)
                    }
                    if detected.scripts.usesUpdates {
                        RepoScriptsSection(plan: detected.scripts, write: $writeScripts)
                    }
                    if !detected.warnings.isEmpty {
                        Section {
                            ForEach(detected.warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                        }
                    }
                    if let addError {
                        Section { Label(addError, systemImage: "xmark.octagon").foregroundStyle(.red) }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Project") { add() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(repoURL == nil || detecting || detected.name.isEmpty)
            }
            .padding()
        }
        .frame(width: 560, height: 600)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            repoURL = url
            detect(url)
        }
    }

    private func detect(_ url: URL) {
        detecting = true
        Task {
            detected = await ProjectDetector.detect(repoPath: url.path)
            detecting = false
        }
    }

    private func add() {
        guard let repoURL else { return }
        if writeScripts, detected.scripts.usesUpdates, !detected.scripts.missing.isEmpty {
            do { try RepoScripts.install(detected.scripts, repoPath: repoURL.path) }
            catch { addError = "Couldn't write the scripts: \(error.localizedDescription)"; return }
        }
        let project = Project(name: detected.name, repoPath: repoURL.path, iosBundleID: detected.iosBundleID,
                              androidPackage: detected.androidPackage, ascAppID: detected.ascAppID,
                              supportsIOS: detected.ios, supportsAndroid: detected.android,
                              policyKey: detected.slug.isEmpty ? "" : "update_policy_\(detected.slug.replacingOccurrences(of: "-", with: "_"))")
        project.iconPath = detected.iconPath
        model.addProject(project)
        dismiss()
    }
}

struct SettingsView: View {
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
                    Button("Save") {
                        try? Keychain.write(Data(expoToken.utf8), account: Secret.expoTokenAccount)
                        expoToken = ""
                        hasToken = Secret.expoToken != nil
                    }
                    .disabled(expoToken.isEmpty)
                }
            } header: {
                Text("Expo")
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
                                .foregroundStyle(claudeStatus.signedIn == true ? .green : .orange)
                            Text(claudeStatus.message).lineLimit(3)
                        } else {
                            Text("Not checked").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Check") { checkClaude() }.disabled(checkingClaude)
                    }
                }
                if let path = claudeStatus?.path {
                    LabeledContent("CLI", value: "\(path)\(claudeStatus?.version.map { " · \($0)" } ?? "")")
                        .font(.caption)
                }
                Picker("Model", selection: $claudeModel) {
                    Text("Account default").tag("")
                    Text("Claude Opus 5.5").tag("claude-opus-5-5")
                    Text("Claude Sonnet 5.5 (faster)").tag("claude-sonnet-5-5")
                }
                if claudeStatus?.signedIn != true {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("One-time setup in Terminal:").font(.caption.weight(.semibold))
                        Text("npm install -g @anthropic-ai/claude-code").font(.caption.monospaced()).textSelection(.enabled)
                        Text("claude   → then type /login and choose your Claude account").font(.caption.monospaced()).textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Claude")
            } footer: {
                Text("OTA reviews run Claude Code on this Mac in headless mode with your Claude subscription. No API key; no tools, so it only sees the changes Harbor sends.")
            }

            Section {
                TextEditor(text: $prelude)
                    .font(.caption.monospaced())
                    .frame(height: 54)
                HStack {
                    Spacer()
                    Button("Reset to Default") { prelude = Shell.defaultPrelude }
                        .disabled(prelude == Shell.defaultPrelude)
                }
            } header: {
                Text("Shell prelude")
            } footer: {
                Text("Runs before every script, e.g. to load a Node version manager that ~/.zprofile doesn't set up.")
            }

            Section {
                Button(checking ? "Checking…" : "Check Login Shell") { checkShell() }.disabled(checking)
                if !shellOutput.isEmpty {
                    Text(shellOutput).font(.caption.monospaced()).textSelection(.enabled)
                }
            } header: {
                Text("Scripts run with /bin/zsh -lc")
            } footer: {
                Text("GUI apps don't inherit your terminal's PATH. Tools must resolve from ~/.zprofile, not only ~/.zshrc.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .onAppear { hasToken = Secret.expoToken != nil }
        .alert("Remove the Expo token?", isPresented: $confirmTokenRemoval) {
            Button("Remove", role: .destructive) {
                Keychain.delete(Secret.expoTokenAccount)
                hasToken = false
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

/// What Harbor will write into a repo that uses EAS Update.
struct RepoScriptsSection: View {
    let plan: RepoScripts.Plan
    @Binding var write: Bool

    var body: some View {
        Section {
            if plan.missing.isEmpty {
                Label("The release scripts are already in the repo.", systemImage: "checkmark.circle").foregroundStyle(.green)
            } else {
                Toggle("Add Harbor's release scripts to the repo", isOn: $write)
                if write {
                    Text(plan.missing.joined(separator: "\n")).font(.caption.monospaced()).foregroundStyle(.secondary)
                    LabeledContent("Branches", value: "\(plan.settings.devBranch) → \(plan.settings.baseBranch)")
                    LabeledContent("OTA channels", value: plan.settings.channels.joined(separator: ", "))
                    LabeledContent("Build profile", value: plan.settings.buildProfile)
                }
            }
            ForEach(plan.notes, id: \.self) { Label($0, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Release scripts")
        } footer: {
            if write && !plan.missing.isEmpty {
                Text("This app uses EAS Update. Harbor writes only missing files, adds /build/ and /.worktrees/ to .gitignore, and commits nothing. Settings go in scripts/harbor.env.")
            }
        }
    }
}

/// Harbor's release scripts in an existing project's repo: add the missing
/// ones, or replace all six with the version bundled in this Harbor.
struct ProjectScriptsSection: View {
    let repoPath: String
    @State private var plan: RepoScripts.Plan?
    @State private var confirmReplace = false
    @State private var result: String?

    var body: some View {
        Section {
            if let plan {
                let present = RepoScripts.files.count - plan.missingScripts.count
                LabeledContent("Scripts", value: "\(present) of \(RepoScripts.files.count) in the repo")
                if !plan.missing.isEmpty {
                    Text(plan.missing.joined(separator: "\n")).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                ForEach(plan.notes, id: \.self) { Label($0, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary) }
                if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Spacer()
                    Button("Replace Scripts…") { confirmReplace = true }
                    Button("Add Missing") { install(replace: false) }.disabled(plan.missing.isEmpty)
                }
            } else {
                ProgressView("Checking the repo…").controlSize(.small)
            }
        } header: {
            Text("Release scripts")
        } footer: {
            Text("Harbor runs scripts/status.sh, release.sh, ota.sh, ota-context.sh and promote.sh in the repo. Per-repo settings live in scripts/harbor.env. Nothing is committed.")
        }
        .task(id: repoPath) { await reload() }
        .alert("Replace the scripts in this repo?", isPresented: $confirmReplace) {
            Button("Replace", role: .destructive) { install(replace: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The six scripts under scripts/ are overwritten with Harbor's version; local edits to them are lost unless committed. scripts/harbor.env and app.version.json are kept.")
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
        } catch {
            result = error.localizedDescription
        }
        Task { await reload() }
    }
}
