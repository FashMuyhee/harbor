import Foundation

/// Harbor's release scripts (Harbor/Resources/RepoScripts), written into an app
/// repo that uses EAS Update when it's added. The scripts are generic; what
/// differs per repo goes in `scripts/harbor.env`, generated here from the
/// repo's git branches, eas.json and `expo config`.
enum RepoScripts {
    /// Bundle resource name → path in the repo. Xcode flattens the resource
    /// folder, so names must be unique.
    static let files: [(resource: String, path: String)] = [
        ("status.sh", "scripts/status.sh"),
        ("release.sh", "scripts/release.sh"),
        ("ota.sh", "scripts/ota.sh"),
        ("ota-context.sh", "scripts/ota-context.sh"),
        ("promote.sh", "scripts/promote.sh"),
        ("native-check.sh", "scripts/native-check.sh"),
        ("harbor-common.sh", "scripts/lib/harbor-common.sh"),
    ]
    static let libPath = "scripts/lib/harbor-common.sh"
    static let settingsPath = "scripts/harbor.env"
    static let versionPath = "app.version.json"
    /// Local build output and the scripts' worktrees; never committed or uploaded to EAS.
    static let ignoreLines = ["/build/", "/.worktrees/"]

    /// Values for scripts/harbor.env (names match lib/harbor-common.sh).
    struct Settings: Sendable, Equatable {
        var baseBranch = "main"
        var devBranch = "dev"
        var buildProfile = "production"
        var channels = ["production", "preview"]
        var localFiles = ["google-services.json", "GoogleService-Info.plist"]
    }

    struct AppVersion: Sendable, Equatable {
        var version: String
        var iosBuildNumber: String
        var androidVersionCode: Int
    }

    /// What adding the scripts to a repo would do.
    struct Plan: Sendable {
        /// The app ships OTA updates (expo-updates or an `updates.url`).
        var usesUpdates = false
        /// Repo paths that don't exist yet: scripts, harbor.env, app.version.json.
        var missing: [String] = []
        var settings = Settings()
        /// Seed for app.version.json when it's missing (from `expo config`).
        var appVersion: AppVersion?
        /// Changes the scripts assume that Harbor doesn't make itself.
        var notes: [String] = []

        var missingScripts: [String] { missing.filter { path in RepoScripts.files.contains { $0.path == path } } }
    }

    // MARK: - Inspect

    /// `expoConfig` is `expo config --json --type public`, when available.
    static func plan(repoPath: String, expoConfig: [String: Any]?) async -> Plan {
        let repo = URL(fileURLWithPath: repoPath, isDirectory: true)
        var plan = Plan()
        let fm = FileManager.default

        let package = readJSON(repo.appending(path: "package.json"))
        let deps = ((package?["dependencies"] as? [String: Any]) ?? [:])
            .merging((package?["devDependencies"] as? [String: Any]) ?? [:]) { a, _ in a }
        let updatesURL = (expoConfig?["updates"] as? [String: Any])?["url"] as? String ?? ""
        plan.usesUpdates = deps["expo-updates"] != nil || !updatesURL.isEmpty

        // Settings.
        plan.settings.baseBranch = await defaultBranch(repoPath) ?? "main"
        for candidate in ["dev", "develop", "development", "staging"] where await branchExists(candidate, repoPath) {
            plan.settings.devBranch = candidate
            break
        }
        let eas = readJSON(repo.appending(path: "eas.json"))
        let builds = (eas?["build"] as? [String: Any]) ?? [:]
        var channels: [String] = []
        for (_, profile) in builds.sorted(by: { $0.key < $1.key }) {
            if let channel = (profile as? [String: Any])?["channel"] as? String, !channels.contains(channel), channel != "development" {
                channels.append(channel)
            }
        }
        if !channels.isEmpty {
            let preferred = ["production", "preview"].filter(channels.contains)
            plan.settings.channels = preferred + channels.filter { !preferred.contains($0) }
        }
        if builds["production"] == nil, let profile = builds.first(where: { (($0.value as? [String: Any])?["channel"] as? String) == "production" })?.key {
            plan.settings.buildProfile = profile
        }
        let firebase = [(expoConfig?["ios"] as? [String: Any])?["googleServicesFile"],
                        (expoConfig?["android"] as? [String: Any])?["googleServicesFile"]]
            .compactMap { ($0 as? String).map { $0.hasPrefix("./") ? String($0.dropFirst(2)) : $0 } }
        if !firebase.isEmpty { plan.settings.localFiles = firebase }

        // Seed version.
        if let config = expoConfig, let version = config["version"] as? String {
            let ios = (config["ios"] as? [String: Any])?["buildNumber"] as? String ?? "1"
            let android = (config["android"] as? [String: Any])?["versionCode"] as? Int ?? 1
            plan.appVersion = AppVersion(version: version, iosBuildNumber: ios, androidVersionCode: android)
        }

        // What's missing.
        let paths = files.map(\.path) + [settingsPath] + (plan.appVersion == nil ? [] : [versionPath])
        plan.missing = paths.filter { !fm.fileExists(atPath: repo.appending(path: $0).path) }

        // Config the scripts rely on but Harbor can't safely edit.
        let configText = ["app.config.ts", "app.config.js"].lazy
            .compactMap { try? String(contentsOf: repo.appending(path: $0), encoding: .utf8) }.first
        if configText == nil {
            plan.notes.append("Use a dynamic app.config.ts so the version can come from app.version.json.")
        } else if configText?.contains("app.version.json") == false && !fm.fileExists(atPath: repo.appending(path: "version.config.js").path) {
            plan.notes.append("app.config.ts should read version, ios.buildNumber and android.versionCode from app.version.json: release.sh bumps that file.")
        }
        if let config = expoConfig, ((config["runtimeVersion"] as? [String: Any])?["policy"] as? String) != "appVersion" {
            plan.notes.append("Set runtimeVersion to RUNTIME_OVERRIDE ?? { policy: 'appVersion' } so each store version is its own OTA runtime.")
        }
        if expoConfig != nil, configText?.contains("OTA_LABEL") == false {
            plan.notes.append("Optional: pass OTA_LABEL and OTA_CRITICAL into extra.otaLabel / extra.otaCritical so the app can show and prioritise updates.")
        }
        if eas != nil, ((eas?["cli"] as? [String: Any])?["appVersionSource"] as? String) != "local" {
            plan.notes.append("eas.json: set cli.appVersionSource to \"local\" so build numbers come from app.version.json.")
        }
        return plan
    }

    // MARK: - Install

    /// Writes the missing files (or, with `replaceScripts`, every script),
    /// and adds the ignore entries. Never commits. Returns the paths written.
    @discardableResult
    static func install(_ plan: Plan, repoPath: String, replaceScripts: Bool = false) throws -> [String] {
        let repo = URL(fileURLWithPath: repoPath, isDirectory: true)
        let fm = FileManager.default
        var written: [String] = []

        // The scripts call into the library they shipped with, so writing any
        // script also brings lib/harbor-common.sh up to date. It's Harbor's
        // file (per-repo settings live in harbor.env), and it stays compatible
        // with older copies of the other scripts.
        let writesScript = replaceScripts || files.contains { $0.path != libPath && plan.missing.contains($0.path) }
        for file in files where replaceScripts || plan.missing.contains(file.path) || (file.path == libPath && writesScript) {
            guard let source = resourceURL(file.resource) else {
                throw HarborError("Harbor's copy of \(file.resource) is missing from the app bundle.")
            }
            let target = repo.appending(path: file.path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contentsOf: source).write(to: target, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            written.append(file.path)
        }
        if plan.missing.contains(settingsPath) {
            try settingsFile(plan.settings).write(to: repo.appending(path: settingsPath), atomically: true, encoding: .utf8)
            written.append(settingsPath)
        }
        if plan.missing.contains(versionPath), let v = plan.appVersion {
            let json = "{\n  \"version\": \"\(v.version)\",\n  \"iosBuildNumber\": \"\(v.iosBuildNumber)\",\n  \"androidVersionCode\": \(v.androidVersionCode)\n}\n"
            try json.write(to: repo.appending(path: versionPath), atomically: true, encoding: .utf8)
            written.append(versionPath)
        }
        for ignore in [".gitignore", ".easignore"] {
            let url = repo.appending(path: ignore)
            // .easignore replaces .gitignore for EAS uploads only when it exists.
            guard ignore == ".gitignore" || fm.fileExists(atPath: url.path) else { continue }
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let present = Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
            let add = ignoreLines.filter { !present.contains($0) && !present.contains(String($0.dropFirst())) }
            guard !add.isEmpty else { continue }
            let block = (text.isEmpty || text.hasSuffix("\n") ? "" : "\n")
                + "\n# Harbor: local build output and release worktrees\n" + add.joined(separator: "\n") + "\n"
            try (text + block).write(to: url, atomically: true, encoding: .utf8)
            written.append(ignore)
        }
        return written
    }

    static func settingsFile(_ s: Settings) -> String {
        func line(_ name: String, _ value: String) -> String {
            // Only plain names: the file is sourced by bash.
            let safe = value.allSatisfy { $0.isLetter || $0.isNumber || "._/- +".contains($0) }
            return safe ? ": \"${\(name):=\(value)}\"" : "# \(name): couldn't use \(value.debugDescription)"
        }
        return """
        # shellcheck shell=bash
        # Harbor settings for this repo, sourced by scripts/lib/harbor-common.sh.
        # Written by Harbor from this repo's git branches, eas.json and app config;
        # edit freely. An environment variable of the same name overrides a value.

        # Branch releases are cut from and `ota.sh --current` publishes.
        \(line("HARBOR_BASE_BRANCH", s.baseBranch))
        # Branch promote.sh moves to the base branch.
        \(line("HARBOR_DEV_BRANCH", s.devBranch))
        # eas.json build profile release.sh builds.
        \(line("HARBOR_BUILD_PROFILE", s.buildProfile))
        # EAS Update channels ota.sh accepts.
        \(line("HARBOR_OTA_CHANNELS", s.channels.joined(separator: " ")))
        # Play service-account JSON (repo-relative) used when
        # GOOGLE_SERVICE_ACCOUNT_KEY_PATH isn't set. Harbor sets that itself.
        \(line("HARBOR_PLAY_KEY_FILE", "google-service-account.json"))
        # Gitignored files the build needs, copied into OTA/fingerprint worktrees.
        \(line("HARBOR_LOCAL_FILES", s.localFiles.joined(separator: " ")))

        """
    }

    // MARK: - Helpers

    private static func resourceURL(_ name: String) -> URL? {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for sub in [nil, "RepoScripts", "RepoScripts/lib"] as [String?] {
            if let url = Bundle.main.url(forResource: base, withExtension: ext, subdirectory: sub) { return url }
        }
        return nil
    }

    private static func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func git(_ args: String, _ repoPath: String) async -> String? {
        guard let out = try? await ScriptProcess.capture(command: "git \(args)", directory: repoPath, environment: JobEnvironment.base()),
              out.termination.succeeded else { return nil }
        let text = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// origin's default branch, else the checked-out branch.
    private static func defaultBranch(_ repoPath: String) async -> String? {
        if let ref = await git("symbolic-ref --short -q refs/remotes/origin/HEAD", repoPath), ref.hasPrefix("origin/") {
            return String(ref.dropFirst("origin/".count))
        }
        if await branchExists("main", repoPath) { return "main" }
        if await branchExists("master", repoPath) { return "master" }
        return await git("rev-parse --abbrev-ref HEAD", repoPath).flatMap { $0 == "HEAD" ? nil : $0 }
    }

    private static func branchExists(_ name: String, _ repoPath: String) async -> Bool {
        if await git("rev-parse -q --verify refs/remotes/origin/\(name)", repoPath) != nil { return true }
        return await git("rev-parse -q --verify refs/heads/\(name)", repoPath) != nil
    }
}
