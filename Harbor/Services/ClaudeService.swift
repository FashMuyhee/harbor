import Foundation

/// `scripts/ota-context.sh` output: what an OTA would ship.
struct OTAContext: Decodable, Sendable {
    var channel: String
    var forceRuntime: Bool
    var errors: [String]
    var targets: [Target]
    var draftMessage: String

    struct Target: Decodable, Sendable, Identifiable {
        var target: String
        var runtimeVersion: String
        var source: String
        var sourceCommit: String
        var since: Since
        var commits: [Commit]
        var files: [File]
        var draftMessage: String
        var diff: String
        var diffTruncated: Bool
        var diffBytes: Int
        var id: String { target }

        var sinceDescription: String {
            switch since.kind {
            case "lastOTA": "since the last OTA\(since.label.map { " (\($0))" } ?? "") at \(Fmt.shortSHA(since.commit))"
            case "buildTag": "since the store build (\(since.label ?? "tag"))"
            default: "no previous OTA or build tag found; showing recent commits"
            }
        }
    }

    struct Since: Decodable, Sendable {
        var kind: String
        var commit: String?
        var label: String?
    }

    struct Commit: Decodable, Sendable, Identifiable {
        var sha: String
        var subject: String
        var author: String
        var date: String
        var cherryPick: Bool
        var id: String { sha }
    }

    struct File: Decodable, Sendable {
        var path: String
        var additions: Int?
        var deletions: Int?
    }

    static func load(repoPath: String, args: [String]) async throws -> OTAContext {
        let out = try await ScriptProcess.capture(command: Shell.command("scripts/ota-context.sh", args),
                                                  directory: repoPath, environment: JobEnvironment.base())
        guard out.termination.succeeded else {
            throw HarborError("ota-context.sh \(out.termination.description): \(out.stderr.suffix(400))")
        }
        do {
            return try JSONDecoder().decode(OTAContext.self, from: Data(out.stdout.utf8))
        } catch {
            throw HarborError("Couldn't read ota-context.sh output: \(error.localizedDescription)")
        }
    }
}

/// Claude's structured review of an OTA.
struct ClaudeReview: Codable, Sendable {
    var summary: String
    var userImpact: String
    var risk: String
    var riskReasons: [String]
    var nativeConcerns: [String]
    var suggestedMessage: String
    var suggestCritical: Bool
    var criticalReason: String
    var suggestedRollout: Int
    var testFocus: [String]

    static let schema = """
    {"type":"object","additionalProperties":false,
     "required":["summary","userImpact","risk","riskReasons","nativeConcerns","suggestedMessage","suggestCritical","criticalReason","suggestedRollout","testFocus"],
     "properties":{
      "summary":{"type":"string","description":"2-3 sentences: what this update changes, for the developer"},
      "userImpact":{"type":"string","description":"One sentence: what users will notice"},
      "risk":{"type":"string","enum":["low","medium","high"]},
      "riskReasons":{"type":"array","items":{"type":"string"},"description":"Concrete reasons for the risk level, each one line"},
      "nativeConcerns":{"type":"array","items":{"type":"string"},"description":"Anything in the changes that looks like it needs native code the installed binary may not have; empty if none"},
      "suggestedMessage":{"type":"string","description":"Update message, at most 100 characters, no version/label prefix"},
      "suggestCritical":{"type":"boolean"},
      "criticalReason":{"type":"string","description":"One line on why it should or shouldn't apply on this launch"},
      "suggestedRollout":{"type":"integer","minimum":1,"maximum":100},
      "testFocus":{"type":"array","items":{"type":"string"},"description":"Up to 5 things to check on a preview build before publishing"}
     }}
    """
}

/// Claude Code CLI in headless mode (`claude -p`), signed in with the user's
/// Claude account — no API key. Runs with no tools, so it can only read what
/// Harbor puts in the prompt.
enum ClaudeCLI {
    static let modelKey = "claudeModel"

    /// Finds `claude` on the login-shell PATH or in its usual install locations.
    private static let locate = #"for c in "$(command -v claude 2>/dev/null)" "$HOME/.local/bin/claude" "$HOME/.claude/local/claude"; do if [ -n "$c" ] && [ -x "$c" ]; then echo "$c"; exit 0; fi; done; exit 1"#

    struct Status: Sendable {
        var path: String?
        var version: String?
        var signedIn: Bool?
        var message: String
    }

    static func status() async -> Status {
        guard let out = try? await ScriptProcess.capture(command: locate, directory: NSHomeDirectory(), environment: JobEnvironment.base()),
              out.termination.succeeded, let path = out.stdout.split(separator: "\n").last.map(String.init), !path.isEmpty else {
            return Status(message: "Claude Code CLI not found. Install it, then sign in once.")
        }
        let version = (try? await ScriptProcess.capture(command: "\(Shell.quote(path)) --version", directory: NSHomeDirectory(),
                                                        environment: JobEnvironment.base()))?.stdout
            .split(separator: "\n").last.map(String.init)
        // A tiny no-tools call tells us whether it's signed in.
        let probe = try? await ScriptProcess.capture(
            command: "\(Shell.quote(path)) -p 'Reply with: ok' --output-format json --tools '' --no-session-persistence",
            directory: NSTemporaryDirectory(), environment: JobEnvironment.base())
        let result = probe.flatMap { parseEnvelope($0.stdout) }
        if let result, !result.isError {
            return Status(path: path, version: version, signedIn: true, message: "Ready")
        }
        let text = result?.text ?? probe?.stderr ?? ""
        let signedOut = text.localizedCaseInsensitiveContains("not logged in") || text.localizedCaseInsensitiveContains("/login")
        return Status(path: path, version: version, signedIn: signedOut ? false : nil,
                      message: signedOut ? "Not signed in. Run `claude` in Terminal and use /login with your Claude account." : String(text.prefix(300)))
    }

    static func review(project: ProjectRef, context: OTAContext, native: NativeCheck?, options: String, model: String?) async throws -> ClaudeReview {
        let dir = FileManager.default.temporaryDirectory.appending(path: "harbor-claude-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let promptFile = dir.appending(path: "prompt.md")
        guard FileManager.default.createFile(atPath: promptFile.path, contents: Data(prompt(project: project, context: context, native: native, options: options).utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw HarborError("Couldn't write the review prompt.")
        }

        var args = ["-p", "Review the OTA update described in the input, following its instructions.",
                    "--output-format", "json", "--json-schema", ClaudeReview.schema,
                    "--tools", "", "--no-session-persistence"]
        if let model, !model.isEmpty { args += ["--model", model] }
        let command = "CLAUDE=\"$(\(locate))\" || { echo 'Claude Code CLI not found' >&2; exit 127; }; \"$CLAUDE\" "
            + args.map(Shell.quote).joined(separator: " ") + " < " + Shell.quote(promptFile.path)
        // Run inside the repo so Claude Code picks up its CLAUDE.md for project context.
        let out = try await ScriptProcess.capture(command: command, directory: project.repoPath, environment: JobEnvironment.base())
        if case .exited(127) = out.termination {
            throw HarborError("Claude Code CLI not found. See Settings → Claude.")
        }
        guard let envelope = parseEnvelope(out.stdout) else {
            throw HarborError("Unexpected output from Claude Code (\(out.termination.description)): \(String((out.stderr + out.stdout).suffix(300)))")
        }
        if envelope.isError {
            if envelope.text.localizedCaseInsensitiveContains("not logged in") {
                throw HarborError("Claude Code isn't signed in. Run `claude` in Terminal and use /login with your Claude account.")
            }
            throw HarborError("Claude: \(envelope.text)")
        }
        guard let data = envelope.structured ?? extractJSON(envelope.text),
              let review = try? JSONDecoder().decode(ClaudeReview.self, from: data) else {
            throw HarborError("Claude's answer wasn't in the expected format: \(envelope.text.prefix(300))")
        }
        return review
    }

    // MARK: - Prompt

    private static func prompt(project: ProjectRef, context: OTAContext, native: NativeCheck?, options: String) -> String {
        var p = """
        # OTA review for \(project.name)

        You are reviewing an EAS Update (an over-the-air JavaScript/asset update) for the Expo / React Native app "\(project.name)" \
        before it is published to the "\(context.channel)" channel.

        Background:
        - An OTA can only change JS and assets. If the new JS calls native code that the installed store binary doesn't have \
        (a new or upgraded native module, config-plugin or app.config native change), users on that binary crash.
        - Harbor decides native compatibility exactly, with Expo's native fingerprint, and blocks publishing on a mismatch. \
        Its result is below when it has been run; treat it as the truth. In nativeConcerns, note risks it can't see \
        (JS that assumes a newer native module, or a native capability the installed binary may lack); don't re-guess it from file names.
        \(context.forceRuntime ? "- This is a FORCE-RUNTIME publish: current main's JS goes to OLDER installed binaries. Be strict about native concerns.\n" : "")
        How to choose suggestions:
        - suggestCritical: true only for crash, security or data-loss fixes users need on this launch; otherwise false.
        - suggestedRollout: 100 for small, low-risk fixes; 10–25 for broad, risky or hard-to-verify changes.
        - suggestedMessage: at most 100 characters, changelog style, no version or label prefix.
        - Be concrete and brief. Base everything only on the material below.

        Options currently chosen in Harbor: \(options)

        """
        for t in context.targets {
            p += "\n## Target \(t.target) (runtime \(t.runtimeVersion)) from \(t.source) @ \(Fmt.shortSHA(t.sourceCommit))\n"
            p += "Range: \(t.sinceDescription)\n\n### Commits (\(t.commits.count))\n"
            for c in t.commits.prefix(60) {
                p += "- \(c.sha.prefix(7)) \(c.subject)\(c.cherryPick ? " [cherry-pick]" : "")\n"
            }
            p += "\n### Changed files (\(t.files.count))\n"
            for f in t.files.prefix(200) {
                p += "- \(f.path) +\(f.additions ?? 0) -\(f.deletions ?? 0)\n"
            }
            if let check = native?.targets.first(where: { $0.target == t.target }) {
                p += "\n### Native check (Expo fingerprint vs the \(check.tag) store build): \(check.verdict)\n"
                for c in check.changes.prefix(40) {
                    p += "- \(c.category): \(c.detail)\(c.commits.isEmpty ? "" : " (" + c.commits.prefix(3).map { $0.sha.prefix(7) + " " + $0.subject }.joined(separator: "; ") + ")")\n"
                }
            } else {
                p += "\n### Native check: not run yet (Harbor runs it before publishing).\n"
            }
            p += "\n### Diff\(t.diffTruncated ? " (truncated from \(t.diffBytes / 1024) KB; lockfiles and binaries excluded)" : "")\n```diff\n\(t.diff)\n```\n"
        }
        return p
    }

    // MARK: - Output parsing

    private struct Envelope {
        var isError: Bool
        var text: String
        var structured: Data?
    }

    /// `claude -p --output-format json` prints one result object; with
    /// --json-schema the answer is in `structured_output` (else in `result`).
    private static func parseEnvelope(_ stdout: String) -> Envelope? {
        guard let start = stdout.firstIndex(of: "{"),
              let object = try? JSONSerialization.jsonObject(with: Data(stdout[start...].utf8)) as? [String: Any] else { return nil }
        let structured = (object["structured_output"]).flatMap { value -> Data? in
            guard JSONSerialization.isValidJSONObject(value) else { return nil }
            return try? JSONSerialization.data(withJSONObject: value)
        }
        return Envelope(isError: object["is_error"] as? Bool ?? false, text: object["result"] as? String ?? "", structured: structured)
    }

    private static func extractJSON(_ text: String) -> Data? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else { return nil }
        return Data(text[start...end].utf8)
    }
}
