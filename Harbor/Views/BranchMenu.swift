import SwiftUI

/// The repo's branches, read with git (fast, local, read-only).
struct GitBranches: Sendable, Equatable {
    /// The checked-out branch, or nil when HEAD is detached.
    var current: String?
    var headSHA = ""
    /// Tracked files with uncommitted changes.
    var changedFiles = 0
    /// Local branches, most recently committed first.
    var local: [String] = []
    /// Branches on origin with no local branch of the same name.
    var remoteOnly: [String] = []
    /// Local branches checked out in another worktree (git refuses to switch
    /// to them here), with that worktree's path relative to the repo.
    var elsewhere: [String: String] = [:]

    static let limit = 30

    static func load(repoPath: String) async throws -> GitBranches {
        let script = """
        git symbolic-ref --short -q HEAD || true
        echo '--'
        git rev-parse --short HEAD
        echo '--'
        git status --porcelain --untracked-files=no | wc -l
        echo '--'
        git for-each-ref --sort=-committerdate --count=\(limit) refs/heads --format='%(refname:short)%09%(worktreepath)'
        echo '--'
        git for-each-ref --sort=-committerdate refs/remotes/origin --format='%(refname:short)'
        """
        let out = try await ScriptProcess.capture(command: script, directory: repoPath, environment: JobEnvironment.base())
        guard out.termination.succeeded else { throw HarborError("git: \(out.stderr.suffix(300))") }
        let parts = out.stdout.components(separatedBy: "--\n").map {
            $0.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        guard parts.count == 5 else { throw HarborError("Couldn't read the repo's branches.") }
        var b = GitBranches()
        b.current = parts[0].first
        b.headSHA = parts[1].first ?? ""
        b.changedFiles = Int(parts[2].first ?? "0") ?? 0
        let root = URL(fileURLWithPath: repoPath).standardizedFileURL.resolvingSymlinksInPath().path
        for line in parts[3] {
            let fields = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard let name = fields.first else { continue }
            b.local.append(name)
            if fields.count > 1 {
                let path = URL(fileURLWithPath: fields[1]).standardizedFileURL.resolvingSymlinksInPath().path
                if path != root {
                    b.elsewhere[name] = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
                }
            }
        }
        let local = Set(b.local)
        b.remoteOnly = Array(parts[4]
            .map { String($0.dropFirst("origin/".count)) }
            .filter { $0 != "HEAD" && !$0.isEmpty && !local.contains($0) }
            .prefix(limit))
        return b
    }

    /// Why Harbor can't switch this checkout to `name`, or nil when it can.
    func switchBlocker(to name: String) -> String? {
        if changedFiles > 0 {
            return "\(changedFiles) tracked file(s) have uncommitted changes. Commit or stash them, then switch to \(name)."
        }
        if let path = elsewhere[name] {
            return "\(name) is checked out in another worktree (\(path)), so git won't check it out here too."
        }
        if !local.contains(name) && !remoteOnly.contains(name) {
            return "There's no \(name) branch here or on origin. Fetch from origin (branch menu) or check scripts/harbor.env."
        }
        return nil
    }

    /// Runs `git switch` to `name`, tracking origin's branch when there's no
    /// local one. Throws git's error. The caller checks `switchBlocker` first.
    func switchTo(_ name: String, repoPath: String) async throws {
        let track = !local.contains(name) && remoteOnly.contains(name)
        let command = track ? "git switch --track " + Shell.quote("origin/\(name)") : "git switch " + Shell.quote(name)
        let out = try await ScriptProcess.capture(command: command, directory: repoPath, environment: JobEnvironment.base())
        guard out.termination.succeeded else { throw HarborError(String(out.stderr.suffix(300))) }
    }
}

extension RepoScripts {
    /// The branch releases are cut from: HARBOR_BASE_BRANCH in
    /// scripts/harbor.env (the same value release.sh checks), else "main".
    static func baseBranch(repoPath: String) -> String {
        let url = URL(fileURLWithPath: repoPath).appendingPathComponent(settingsPath)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "main" }
        for name in ["HARBOR_BASE_BRANCH", "RELEASE_BRANCH"] {
            // `: "${NAME:=value}"` (what Harbor writes) or a plain `NAME=value`.
            let pattern = #"^\s*(?::\s*"\$\{"# + name + #":=([^}"]+)\}"|(?:export\s+)?"# + name + #"=["']?([^"'\s#]+))"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { continue }
            for group in 1...2 {
                if let range = Range(match.range(at: group), in: text) {
                    let value = text[range].trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty { return value }
                }
            }
        }
        return "main"
    }
}

/// Shows the checked-out branch in an app's header and switches branches.
/// Switching is refused while a job runs for the app (scripts use this
/// checkout) or while tracked files have uncommitted changes.
struct BranchMenu: View {
    @Environment(AppModel.self) private var model
    let project: Project

    @State private var branches: GitBranches?
    @State private var error: String?
    @State private var working: String?
    @State private var blockedSwitch: String?

    private var busy: Bool {
        model.jobs.hasActiveJob(for: project.id, kinds: [.build, .ota, .preview, .store])
    }

    private var title: String {
        guard let branches else { return error == nil ? "…" : "git?" }
        return branches.current ?? "detached @ \(branches.headSHA)"
    }

    var body: some View {
        Menu {
            if let branches {
                if busy {
                    Text("A job is running for \(project.name): switch when it finishes")
                }
                if branches.changedFiles > 0 {
                    Text("\(branches.changedFiles) file(s) with uncommitted changes: commit or stash them to switch")
                }
                Section("Switch to") {
                    ForEach(branches.local, id: \.self) { name in
                        Button {
                            switchTo(name, track: false)
                        } label: {
                            if name == branches.current {
                                Label(name, systemImage: "checkmark")
                            } else if let path = branches.elsewhere[name] {
                                Text("\(name) (checked out in \(path))")
                            } else {
                                Text(name)
                            }
                        }
                        .disabled(name == branches.current || branches.elsewhere[name] != nil || busy)
                    }
                }
                if !branches.remoteOnly.isEmpty {
                    Section("Check out from origin") {
                        ForEach(branches.remoteOnly, id: \.self) { name in
                            Button { switchTo(name, track: true) } label: { Label(name, systemImage: "arrow.down.circle") }
                                .disabled(busy)
                        }
                    }
                }
                Divider()
            }
            Button("Fetch from origin", systemImage: "arrow.triangle.2.circlepath") { fetch() }
            if let current = branches?.current {
                Button("Copy Branch Name", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(current, forType: .string)
                }
            }
        } label: {
            HStack(spacing: 5) {
                if working != nil {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "arrow.triangle.branch")
                }
                Text(working ?? title).font(.geist(.callout, .medium)).lineLimit(1)
                if (branches?.changedFiles ?? 0) > 0 {
                    Circle().fill(Tone.warning.color).frame(width: 6, height: 6)
                }
            }
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.large)
        .fixedSize()
        .help(helpText)
        .task(id: reloadKey) { await reload() }
        .alert("Commit or stash your changes first", isPresented: Binding(get: { blockedSwitch != nil }, set: { if !$0 { blockedSwitch = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("\(branches?.changedFiles ?? 0) tracked file(s) in \(project.displayPath) have uncommitted changes. Harbor doesn't carry them over to \(blockedSwitch ?? "another branch") or stash them for you.")
        }
    }

    private var helpText: String {
        if let error { return error }
        guard let branches else { return "Reading branches…" }
        var text = "Checked out: \(branches.current ?? "detached HEAD at \(branches.headSHA)")"
        if branches.changedFiles > 0 { text += " · \(branches.changedFiles) uncommitted change(s)" }
        return text + ". Click to switch branches."
    }

    /// Re-read after each status refresh (scripts and the user's terminal can switch branches too).
    private var reloadKey: String {
        "\(project.id)|\(model.status.reports[project.id]?.generatedAt ?? "")"
    }

    private func reload() async {
        do {
            branches = try await GitBranches.load(repoPath: project.repoPath)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func fetch() {
        run("Fetching…", "git fetch --prune origin", success: nil)
    }

    private func switchTo(_ name: String, track: Bool) {
        guard !busy else { return }
        if (branches?.changedFiles ?? 0) > 0 {
            blockedSwitch = name
            return
        }
        let command = track ? "git switch --track " + Shell.quote("origin/\(name)") : "git switch " + Shell.quote(name)
        run("Switching to \(name)…", command, success: "Switched to \(name)")
    }

    private func run(_ activity: String, _ command: String, success: String?) {
        working = activity
        let repoPath = project.repoPath, ref = project.ref, name = project.name
        Task {
            defer { working = nil }
            do {
                let out = try await ScriptProcess.capture(command: command, directory: repoPath, environment: JobEnvironment.base())
                guard out.termination.succeeded else {
                    model.toasts.show(.danger, "git didn't finish", message: String(out.stderr.suffix(300)))
                    await reload()
                    return
                }
                await reload()
                working = nil
                if let success {
                    model.toasts.show(.success, success, message: name)
                    await model.status.refresh(ref)
                }
            } catch {
                model.toasts.show(.danger, "git didn't run", message: error.localizedDescription)
            }
        }
    }
}

extension View {
    /// Re-reads the repo's branches after each status refresh, like BranchMenu.
    func readingBranches(of project: Project, model: AppModel, into branches: Binding<GitBranches?>) -> some View {
        task(id: "\(project.id)|\(model.status.reports[project.id]?.generatedAt ?? "")") {
            if let b = try? await GitBranches.load(repoPath: project.repoPath) { branches.wrappedValue = b }
        }
    }
}
