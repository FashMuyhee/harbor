import Foundation

/// One fingerprint source that differs from the store build, as native-check.sh
/// and ota.sh report it: what it is, and the commits that changed it.
struct NativeChange: Codable, Sendable, Hashable, Identifiable {
    var op: String
    /// e.g. "Native module", "App config", "Config plugin", ".gitignore (doesn't change the build)".
    var category: String
    /// e.g. "expo-camera 17.0.1 → 17.0.2", "expoConfig", "plugins/withPip.js".
    var detail: String
    var path: String?
    var reasons: [String]
    var commits: [Commit]
    var id: String { category + "|" + detail }

    /// Listed for completeness, but can't change the native build.
    var isGitignore: Bool { reasons == ["bareGitIgnore"] }

    struct Commit: Codable, Sendable, Hashable, Identifiable {
        var sha: String
        var subject: String
        var id: String { sha }
    }
}

/// `scripts/native-check.sh` output: whether code needs a new store build,
/// decided by Expo's native fingerprint, never by guessing from file names.
struct NativeCheck: Codable, Sendable {
    var targets: [Target]

    struct Target: Codable, Sendable, Identifiable {
        var target: String
        var runtimeVersion: String
        var tag: String
        var source: String?
        var checkedCommit: String?
        /// same, gitignore-only, native or error.
        var verdict: String
        var error: String?
        var changes: [NativeChange]
        var id: String { target }

        var isNative: Bool { verdict == "native" }
        var canShipOTA: Bool { verdict == "same" || verdict == "gitignore-only" }
    }

    /// Commits (full SHAs) that changed a native fingerprint source.
    var nativeCommits: Set<String> {
        Set(targets.flatMap { $0.changes.filter { !$0.isGitignore }.flatMap { $0.commits.map(\.sha) } })
    }

    static func load(repoPath: String, args: [String]) async throws -> NativeCheck {
        let out = try await ScriptProcess.capture(command: Shell.command("scripts/native-check.sh", args),
                                                  directory: repoPath, environment: JobEnvironment.base())
        guard out.termination.succeeded else {
            throw HarborError("native-check.sh \(out.termination.description): \(out.stderr.suffix(400))")
        }
        do {
            return try JSONDecoder().decode(NativeCheck.self, from: Data(out.stdout.utf8))
        } catch {
            throw HarborError("Couldn't read native-check.sh output: \(error.localizedDescription)")
        }
    }
}
