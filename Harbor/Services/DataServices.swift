import Foundation
import Observation
import SwiftData

/// Runs `scripts/status.sh` and keeps the decoded report per project.
@MainActor @Observable
final class StatusService {
    private(set) var reports: [UUID: StatusReport] = [:]
    private(set) var errors: [UUID: String] = [:]
    private(set) var loading: Set<UUID> = []
    @ObservationIgnored private var attemptedAt: [UUID: Date] = [:]
    @ObservationIgnored private let context: ModelContext

    init(context: ModelContext) { self.context = context }

    func warm(_ project: Project) {
        if let data = project.statusJSON, let report = try? StatusReport.decode(data) {
            reports[project.id] = report
        }
    }

    func isStale(_ project: Project, after interval: TimeInterval) -> Bool {
        let last = [project.statusFetchedAt, attemptedAt[project.id]].compactMap(\.self).max()
        return last.map { -$0.timeIntervalSinceNow > interval } ?? true
    }

    func refresh(_ ref: ProjectRef) async {
        guard !loading.contains(ref.id) else { return }
        loading.insert(ref.id)
        defer { loading.remove(ref.id) }
        attemptedAt[ref.id] = .now

        let script = URL(fileURLWithPath: ref.repoPath).appending(path: "scripts/status.sh").path
        guard FileManager.default.isExecutableFile(atPath: script) else {
            errors[ref.id] = "scripts/status.sh not found in the repo."
            return
        }
        do {
            let out = try await ScriptProcess.capture(command: "scripts/status.sh", directory: ref.repoPath, environment: JobEnvironment.base())
            guard out.termination.succeeded else {
                errors[ref.id] = "status.sh \(out.termination.description): \(out.stderr.suffix(400))"
                return
            }
            let data = Data(out.stdout.utf8)
            reports[ref.id] = try StatusReport.decode(data)
            errors[ref.id] = nil
            if let project = context.project(ref.id) {
                project.statusJSON = data
                project.statusFetchedAt = .now
            }
        } catch {
            errors[ref.id] = "Couldn't read status.sh output: \(error.localizedDescription)"
        }
    }
}

/// Live store data from App Store Connect and Google Play, cached on the project.
@MainActor @Observable
final class StoreService {
    private(set) var snapshots: [UUID: StoreSnapshot] = [:]
    private(set) var loading: Set<UUID> = []
    @ObservationIgnored private var attemptedAt: [UUID: Date] = [:]
    @ObservationIgnored private let context: ModelContext

    init(context: ModelContext) { self.context = context }

    func warm(_ project: Project) {
        if let data = project.storeJSON, let snapshot = try? JSONDecoder().decode(StoreSnapshot.self, from: data) {
            snapshots[project.id] = snapshot
        }
    }

    func isStale(_ project: Project, after interval: TimeInterval) -> Bool {
        let last = [project.storeFetchedAt, attemptedAt[project.id]].compactMap(\.self).max()
        return last.map { -$0.timeIntervalSinceNow > interval } ?? true
    }

    func refresh(_ ref: ProjectRef) async {
        guard !loading.contains(ref.id) else { return }
        loading.insert(ref.id)
        defer { loading.remove(ref.id) }
        attemptedAt[ref.id] = .now

        var snapshot = snapshots[ref.id] ?? StoreSnapshot()
        async let ios = fetchIOS(ref)
        async let play = fetchPlay(ref)
        (snapshot.ios, snapshot.iosError) = Self.split(await ios, keeping: snapshot.ios)
        (snapshot.play, snapshot.playError) = Self.split(await play, keeping: snapshot.play)
        snapshot.fetchedAt = .now
        snapshots[ref.id] = snapshot

        if let project = context.project(ref.id) {
            project.storeJSON = try? JSONEncoder().encode(snapshot)
            project.storeFetchedAt = .now
        }
    }

    /// On error, keep the last good data alongside the message.
    private static func split<T>(_ result: Result<T, Error>?, keeping old: T?) -> (T?, String?) {
        switch result {
        case nil: (nil, nil)
        case .success(let value): (value, nil)
        case .failure(let error): (old, error.localizedDescription)
        }
    }

    private nonisolated func fetchIOS(_ ref: ProjectRef) async -> Result<IOSStore, Error>? {
        guard ref.ios else { return nil }
        guard !ref.ascAppID.isEmpty else { return .failure(HarborError("Set the App Store Connect app ID in project settings.")) }
        guard let credentials = ASCCredentials.load(ref.id) else {
            return .failure(HarborError("Add an App Store Connect API key in project settings."))
        }
        do { return .success(try await AppStoreConnectClient(credentials: credentials).fetch(appID: ref.ascAppID)) }
        catch { return .failure(error) }
    }

    private nonisolated func fetchPlay(_ ref: ProjectRef) async -> Result<[PlayTrack], Error>? {
        guard ref.android else { return nil }
        guard !ref.androidPackage.isEmpty else { return .failure(HarborError("Set the Android package name in project settings.")) }
        guard let account = PlayServiceAccount.load(ref.id) else {
            return .failure(HarborError("Add a Play service-account JSON in project settings."))
        }
        do { return .success(try await GooglePlayClient(account: account).tracks(packageName: ref.androidPackage)) }
        catch { return .failure(error) }
    }
}

extension ModelContext {
    func project(_ id: UUID) -> Project? {
        try? fetch(FetchDescriptor<Project>(predicate: #Predicate { $0.id == id })).first
    }
}

/// Fills in a new project's details from its repo.
struct DetectedProject: Sendable {
    var name = ""
    var iosBundleID = ""
    var androidPackage = ""
    var ascAppID = ""
    var slug = ""
    var iconPath = ""
    var ios = true
    var android = true
    var warnings: [String] = []
    /// Harbor's release scripts for this repo (written on add when it uses EAS Update).
    var scripts = RepoScripts.Plan()

    // What the Add App checklist shows.
    var isGitRepo = false
    var hasPackageJSON = false
    var hasExpo = false
    var hasEASJSON = false
    /// Why `expo config` couldn't be read, if it couldn't.
    var configError: String?
}

enum ProjectDetector {
    static func detect(repoPath: String) async -> DetectedProject {
        var result = DetectedProject()
        let repo = URL(fileURLWithPath: repoPath)
        result.name = repo.lastPathComponent
        let fm = FileManager.default
        result.isGitRepo = fm.fileExists(atPath: repo.appending(path: ".git").path)
        result.hasEASJSON = fm.fileExists(atPath: repo.appending(path: "eas.json").path)
        if let data = try? Data(contentsOf: repo.appending(path: "package.json")),
           let package = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            result.hasPackageJSON = true
            let deps = ((package["dependencies"] as? [String: Any]) ?? [:]).merging((package["devDependencies"] as? [String: Any]) ?? [:]) { a, _ in a }
            result.hasExpo = deps["expo"] != nil
        }

        // `expo config` resolves app.config.ts exactly as EAS will.
        var config: [String: Any]?
        do {
            let out = try await ScriptProcess.capture(command: "npx --no-install expo config --json --type public",
                                                      directory: repoPath, environment: JobEnvironment.base())
            if out.termination.succeeded, let start = out.stdout.firstIndex(of: "{"),
               let json = try JSONSerialization.jsonObject(with: Data(out.stdout[start...].utf8)) as? [String: Any] {
                config = json
                result.name = json["name"] as? String ?? result.name
                result.slug = json["slug"] as? String ?? ""
                result.iosBundleID = (json["ios"] as? [String: Any])?["bundleIdentifier"] as? String ?? ""
                result.androidPackage = (json["android"] as? [String: Any])?["package"] as? String ?? ""
                let icon = (json["ios"] as? [String: Any])?["icon"] as? String ?? json["icon"] as? String ?? ""
                result.iconPath = icon.hasPrefix("./") ? String(icon.dropFirst(2)) : icon
                if let platforms = json["platforms"] as? [String] {
                    result.ios = platforms.contains("ios")
                    result.android = platforms.contains("android")
                }
            } else {
                result.configError = "`expo config` failed (\(out.termination.description))."
                result.warnings.append("`expo config` failed (\(out.termination.description)); fill the details in by hand.")
            }
        } catch {
            result.configError = "Couldn't run `expo config`: \(error.localizedDescription)"
            result.warnings.append("Couldn't run `expo config`: \(error.localizedDescription)")
        }

        if let data = try? Data(contentsOf: repo.appending(path: "eas.json")),
           let eas = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ios = ((eas["submit"] as? [String: Any])?["production"] as? [String: Any])?["ios"] as? [String: Any] {
            result.ascAppID = (ios["ascAppId"] as? String) ?? (ios["ascAppId"] as? Int).map(String.init) ?? ""
        }

        result.scripts = await RepoScripts.plan(repoPath: repoPath, expoConfig: config)
        if !result.scripts.usesUpdates {
            for script in ["status.sh", "release.sh", "ota.sh"]
            where !FileManager.default.isExecutableFile(atPath: repo.appending(path: "scripts/\(script)").path) {
                result.warnings.append("scripts/\(script) is missing.")
            }
        }
        return result
    }
}
