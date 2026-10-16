import CryptoKit
import Foundation

/// Uploads a build release.sh made (build/<platform>-<version>.<ext>) to the
/// stores, in place of `eas submit`: Play through the Edits API, the App Store
/// through the App Store Connect build-upload API. With `commit: false` both
/// check without changing anything visible: Play uploads into an edit,
/// validates it and discards it; the App Store only reads.
enum StoreUpload {
    typealias Log = StorePromotion.Log

    static func artifact(repoPath: String, platform: String, version: String) -> URL {
        URL(fileURLWithPath: repoPath, isDirectory: true)
            .appending(path: "build/\(platform)-\(version).\(platform == "ios" ? "ipa" : "aab")")
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    // MARK: Google Play

    struct PlayRequest: Sendable {
        var packageName: String
        var bundle: URL
        var versionName: String
        var track = "internal"
        var releaseNotes = ""
        /// From app.version.json / release.sh, when known: the upload must match it.
        var expectedVersionCode: Int?
    }

    @discardableResult
    static func uploadPlay(_ r: PlayRequest, account: PlayServiceAccount, commit: Bool, log: @escaping Log) async throws -> Int {
        guard let size = fileSize(r.bundle) else { throw HarborError("No bundle at \(r.bundle.path).") }
        let client = GooglePlayClient(account: account)
        let token = try await client.accessToken()
        let app = "applications/\(r.packageName)"
        struct Edit: Decodable { var id: String }
        let edit = try JSONDecoder().decode(Edit.self, from: try await client.call("POST", "\(app)/edits", token: token))
        await log("Play: opened edit \(edit.id)")
        var committed = false
        defer {
            if !committed {
                Task { _ = try? await client.call("DELETE", "\(app)/edits/\(edit.id)", token: token) }
            }
        }

        // A versionCode Play already has can't be uploaded again; say where it is before sending the file.
        if let expected = r.expectedVersionCode {
            struct Tracks: Decodable { var tracks: [PlayTrack]? }
            let tracks = (try? JSONDecoder().decode(Tracks.self, from: try await client.call("GET", "\(app)/edits/\(edit.id)/tracks", token: token)))?.tracks ?? []
            if let on = tracks.first(where: { $0.releases?.contains { $0.versionCodes?.contains(String(expected)) == true } == true }) {
                throw HarborError("versionCode \(expected) is already on Play (\(on.track) track); nothing to upload. Promote it instead, or release a new build.")
            }
        }

        // Streamed from disk: URLSession reads the file as it sends it.
        await log("Play: uploading \(r.bundle.lastPathComponent) (\(byteCount(size)))…")
        var request = URLRequest(url: URL(string:
            "https://androidpublisher.googleapis.com/upload/androidpublisher/v3/\(app)/edits/\(edit.id)/bundles?uploadType=media")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.upload(
            for: request, fromFile: r.bundle, delegate: UploadProgress(label: "Play", log: log))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            struct GError: Decodable { struct E: Decodable { var message: String? }; var error: E }
            let message = (try? JSONDecoder().decode(GError.self, from: data))?.error.message
            throw HarborError("Play bundle upload HTTP \(status)\(message.map { " — \($0)" } ?? "")")
        }
        struct Bundle: Decodable { var versionCode: Int; var sha256: String? }
        let bundle = try JSONDecoder().decode(Bundle.self, from: data)
        await log("✓ Play: bundle uploaded, versionCode \(bundle.versionCode)")
        if let expected = r.expectedVersionCode, expected != bundle.versionCode {
            throw HarborError("The bundle is versionCode \(bundle.versionCode), but \(r.versionName) should be \(expected).")
        }

        struct Details: Decodable { var defaultLanguage: String? }
        let language = (try? JSONDecoder().decode(Details.self, from: try await client.call("GET", "\(app)/edits/\(edit.id)/details", token: token)))?.defaultLanguage ?? "en-US"
        let notes = r.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        var release: [String: Any] = ["name": r.versionName, "versionCodes": [String(bundle.versionCode)], "status": "completed"]
        if !notes.isEmpty { release["releaseNotes"] = [["language": language, "text": String(notes.prefix(500))]] }
        _ = try await client.call("PUT", "\(app)/edits/\(edit.id)/tracks/\(r.track)", token: token,
                                  body: ["track": r.track, "releases": [release]])
        await log("✓ Play: \(r.track) set to \(r.versionName) (\(bundle.versionCode)), 100%\(notes.isEmpty ? ", no release notes" : ", notes in \(language)")")
        _ = try await client.call("POST", "\(app)/edits/\(edit.id):validate", token: token)
        await log("✓ Play: edit validated")

        if commit {
            _ = try await client.call("POST", "\(app)/edits/\(edit.id):commit", token: token)
            committed = true
            await log("✓ Play: committed. \(r.versionName) (\(bundle.versionCode)) is on \(r.track).")
        } else {
            await log("Check only: edit discarded, nothing changed on Play.")
        }
        return bundle.versionCode
    }

    // MARK: App Store

    struct AppStoreRequest: Sendable {
        var appID: String
        var ipa: URL
        /// How long to wait for Apple to finish processing before giving up waiting.
        var processingTimeout: Duration = .seconds(45 * 60)
    }

    struct IPAInfo: Sendable { var version: String; var buildNumber: String; var bundleID: String }

    /// Info.plist of the .ipa's app, read with unzip (no extraction to disk).
    @concurrent static func ipaInfo(_ ipa: URL) async throws -> IPAInfo {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", ipa.path, "Payload/*.app/Info.plist"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = plist["CFBundleShortVersionString"] as? String,
              let build = plist["CFBundleVersion"] as? String else {
            throw HarborError("Couldn't read Payload/*.app/Info.plist from \(ipa.lastPathComponent).")
        }
        return IPAInfo(version: version, buildNumber: build, bundleID: plist["CFBundleIdentifier"] as? String ?? "")
    }

    static func uploadAppStore(_ r: AppStoreRequest, credentials: ASCCredentials, commit: Bool, log: Log) async throws {
        guard let size = fileSize(r.ipa) else { throw HarborError("No .ipa at \(r.ipa.path).") }
        let asc = AppStoreConnectClient(credentials: credentials)
        let info = try await ipaInfo(r.ipa)
        await log("✓ App Store: \(r.ipa.lastPathComponent) is \(info.bundleID) \(info.version) (\(info.buildNumber)), \(byteCount(size))")

        struct App: Decodable { struct D: Decodable { struct A: Decodable { var bundleId: String? }; var attributes: A? }; var data: D }
        let app = try JSONDecoder().decode(App.self, from: try await asc.send("GET", "apps/\(r.appID)", query: ["fields[apps]": "bundleId"]))
        if let bundleID = app.data.attributes?.bundleId, bundleID != info.bundleID {
            throw HarborError("App Store Connect app \(r.appID) is \(bundleID), but the .ipa is \(info.bundleID).")
        }
        struct Builds: Decodable { struct D: Decodable { struct A: Decodable { var processingState: String? }; var attributes: A? }; var data: [D] }
        let existing = try JSONDecoder().decode(Builds.self, from: try await asc.send("GET", "builds", query: [
            "filter[app]": r.appID, "filter[version]": info.buildNumber, "filter[preReleaseVersion.version]": info.version,
            "fields[builds]": "processingState", "limit": "1",
        ]))
        if let build = existing.data.first {
            throw HarborError("Build \(info.version) (\(info.buildNumber)) is already in App Store Connect (\(build.attributes?.processingState ?? "?")).")
        }
        await log("✓ App Store: build \(info.buildNumber) of \(info.version) isn't uploaded yet")

        guard commit else {
            await log("  would upload \(r.ipa.lastPathComponent) with the build-upload API, then wait for Apple to process it")
            await log("Check only: nothing changed in App Store Connect.")
            return
        }

        // 1. The upload, and a reservation for its one file.
        struct One<A: Decodable>: Decodable { struct D: Decodable { var id: String; var attributes: A? }; var data: D }
        struct NoAttributes: Decodable {}
        let upload = try JSONDecoder().decode(One<NoAttributes>.self, from: try await asc.send("POST", "buildUploads", body: ["data": [
            "type": "buildUploads",
            "attributes": ["cfBundleShortVersionString": info.version, "cfBundleVersion": info.buildNumber, "platform": "IOS"],
            "relationships": ["app": ["data": ["type": "apps", "id": r.appID]]],
        ]])).data.id
        await log("App Store: started build upload \(upload)")
        var done = false
        defer {
            if !done { Task { _ = try? await asc.send("DELETE", "buildUploads/\(upload)") } }
        }

        struct FileA: Decodable { var uploadOperations: [Operation]? }
        let file = try JSONDecoder().decode(One<FileA>.self, from: try await asc.send("POST", "buildUploadFiles", body: ["data": [
            "type": "buildUploadFiles",
            "attributes": ["assetType": "ASSET", "fileName": r.ipa.lastPathComponent, "fileSize": size, "uti": "com.apple.ipa"],
            "relationships": ["buildUpload": ["data": ["type": "buildUploads", "id": upload]]],
        ]])).data
        let operations = file.attributes?.uploadOperations ?? []
        guard !operations.isEmpty else { throw HarborError("App Store Connect returned no upload operations.") }

        // 2. The parts, then commit with the file's checksum.
        await log("App Store: uploading \(byteCount(size)) in \(operations.count) part(s)…")
        try await sendParts(of: r.ipa, operations, log: log)
        let md5 = try await md5Hex(r.ipa)
        _ = try await asc.send("PATCH", "buildUploadFiles/\(file.id)", body: ["data": [
            "type": "buildUploadFiles", "id": file.id,
            "attributes": ["uploaded": true, "sourceFileChecksums": ["file": ["algorithm": "MD5", "hash": md5]]],
        ]])
        done = true
        await log("✓ App Store: upload committed; Apple is checking it")

        // 3. Wait for the upload to be accepted, then for the build to process.
        let deadline = ContinuousClock.now + r.processingTimeout
        let buildID = try await waitForUpload(upload, asc: asc, deadline: deadline, log: log)
        guard let buildID else { return }
        try await waitForProcessing(buildID, info: info, asc: asc, deadline: deadline, log: log)
    }

    struct Operation: Decodable, Sendable {
        var method: String?
        var url: String
        var offset: Int64?
        var length: Int64?
        var requestHeaders: [Header]?
        struct Header: Decodable, Sendable { var name: String; var value: String? }
    }

    /// Each part is read from disk on its own, so only one part is in memory.
    /// The signed part URLs are never logged.
    @concurrent private static func sendParts(of file: URL, _ operations: [Operation], log: Log) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var lastReported = -1
        for (index, op) in operations.enumerated() {
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(op.offset ?? 0))
            let part = try handle.read(upToCount: Int(op.length ?? 0)) ?? Data()
            guard let url = URL(string: op.url) else { throw HarborError("Upload part \(index + 1) has a bad URL.") }
            var request = URLRequest(url: url)
            request.httpMethod = op.method ?? "PUT"
            request.timeoutInterval = 600
            for header in op.requestHeaders ?? [] { request.setValue(header.value, forHTTPHeaderField: header.name) }
            let (_, response) = try await URLSession.shared.upload(for: request, from: part)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                throw HarborError("App Store upload part \(index + 1)/\(operations.count) failed: HTTP \(status)")
            }
            let percent = (index + 1) * 100 / operations.count
            if percent / 10 > lastReported / 10 || index == operations.count - 1 {
                lastReported = percent
                await log("  \(percent)% (\(index + 1)/\(operations.count) parts)")
            }
        }
    }

    @concurrent private static func md5Hex(_ file: URL) async throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var md5 = Insecure.MD5()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { md5.update(data: chunk) }
        return md5.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Polls the build upload until Apple accepts it (returns the build's ID)
    /// or rejects it (throws with Apple's reasons). nil: still waiting at the deadline.
    private static func waitForUpload(_ upload: String, asc: AppStoreConnectClient, deadline: ContinuousClock.Instant, log: Log) async throws -> String? {
        struct Upload: Decodable {
            struct D: Decodable {
                struct A: Decodable {
                    struct S: Decodable {
                        struct Detail: Decodable { var code: String?; var description: String? }
                        var state: String?; var errors: [Detail]?; var warnings: [Detail]?
                    }
                    var state: S?
                }
                var attributes: A?
                struct R: Decodable { struct B: Decodable { struct L: Decodable { var id: String }; var data: L? }; var build: B? }
                var relationships: R?
            }
            var data: D
        }
        var last = ""
        while ContinuousClock.now < deadline {
            let u = try JSONDecoder().decode(Upload.self, from: try await asc.send("GET", "buildUploads/\(upload)", query: ["include": "build"]))
            let s = u.data.attributes?.state
            let state = s?.state ?? "UNKNOWN"
            if state != last { await log("  upload \(Fmt.state(state))"); last = state }
            for w in s?.warnings ?? [] { await log("! \(w.description ?? w.code ?? "warning")") }
            switch state {
            case "COMPLETE":
                if let id = u.data.relationships?.build?.data?.id { return id }
            case "FAILED":
                let reasons = (s?.errors ?? []).map { $0.description ?? $0.code ?? "?" }.joined(separator: "; ")
                throw HarborError("Apple rejected the upload\(reasons.isEmpty ? "" : ": \(reasons)")")
            default:
                break
            }
            try await Task.sleep(for: .seconds(15))
        }
        await log("! Gave up waiting; the upload is still \(Fmt.state(last)). Check TestFlight later.")
        return nil
    }

    private static func waitForProcessing(_ buildID: String, info: IPAInfo, asc: AppStoreConnectClient, deadline: ContinuousClock.Instant, log: Log) async throws {
        struct Build: Decodable { struct D: Decodable { struct A: Decodable { var processingState: String? }; var attributes: A? }; var data: D }
        var last = ""
        while ContinuousClock.now < deadline {
            let b = try JSONDecoder().decode(Build.self, from: try await asc.send("GET", "builds/\(buildID)", query: ["fields[builds]": "processingState"]))
            let state = b.data.attributes?.processingState ?? "UNKNOWN"
            if state != last { await log("  build \(Fmt.state(state))"); last = state }
            switch state {
            case "VALID":
                await log("✓ App Store: \(info.version) (\(info.buildNumber)) processed and on TestFlight")
                return
            case "INVALID", "FAILED":
                throw HarborError("Apple marked build \(info.buildNumber) \(state); see App Store Connect for why.")
            default:
                try await Task.sleep(for: .seconds(30))
            }
        }
        await log("! Gave up waiting; build \(info.buildNumber) is still \(Fmt.state(last)). It shows on TestFlight once it's processed.")
    }

    // MARK: Helpers

    static func byteCount(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    /// Logs a streamed upload's progress every 10%.
    private final class UploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let label: String
        let log: Log
        private var lastDecile = -1
        private let lock = NSLock()

        init(label: String, log: @escaping Log) {
            self.label = label
            self.log = log
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            guard totalBytesExpectedToSend > 0 else { return }
            let decile = Int(totalBytesSent * 10 / totalBytesExpectedToSend)
            let report = lock.withLock {
                defer { lastDecile = max(lastDecile, decile) }
                return decile > lastDecile
            }
            guard report else { return }
            let line = "  \(label): \(decile * 10)% (\(byteCount(totalBytesSent)))"
            let log = log
            Task { @MainActor in log(line) }
        }
    }
}

// MARK: - As a job

extension StoreUpload {
    struct Plan: Equatable, Sendable {
        var version: String
        var ios: Bool
        var android: Bool
        var track: String
        var releaseNotes: String
        var iosArtifact: URL?
        var androidArtifact: URL?
        var expectedVersionCode: Int?
    }

    /// Uploads each platform in `plan` as one in-app job. One store failing
    /// doesn't stop the other; the job fails if either did. `passed` hears
    /// each platform ("ios", "android") that got through.
    @MainActor @discardableResult
    static func enqueue(_ plan: Plan, project: ProjectRef, jobs: JobQueue, commit: Bool, title: String? = nil,
                        passed: (@MainActor (String) -> Void)? = nil) -> Job {
        let platforms = [plan.ios ? "ios" : nil, plan.android ? "android" : nil].compactMap(\.self)
        let ipa = plan.iosArtifact ?? artifact(repoPath: project.repoPath, platform: "ios", version: plan.version)
        let aab = plan.androidArtifact ?? artifact(repoPath: project.repoPath, platform: "android", version: plan.version)
        return jobs.runInApp(
            project: project,
            title: title ?? "\(commit ? "Upload" : "Check upload") \(plan.version) (\(platforms.joined(separator: " + ")))",
            summary: [commit ? "--upload" : "--check", plan.version, "--platform", platforms.joined(separator: ","), "--track", plan.track]
        ) { log in
            var failures: [String] = []
            if plan.ios {
                do {
                    guard let creds = ASCCredentials.load(project.id) else { throw HarborError("No App Store Connect key in Settings.") }
                    guard !project.ascAppID.isEmpty else { throw HarborError("No App Store Connect app ID in Settings.") }
                    try await uploadAppStore(.init(appID: project.ascAppID, ipa: ipa), credentials: creds, commit: commit, log: log)
                    passed?("ios")
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    log("✗ App Store: \(error.localizedDescription)")
                    failures.append("App Store")
                }
            }
            if plan.android {
                do {
                    guard let account = PlayServiceAccount.load(project.id) else { throw HarborError("No Play service account in Settings.") }
                    guard !project.androidPackage.isEmpty else { throw HarborError("No Android package in Settings.") }
                    try await uploadPlay(.init(packageName: project.androidPackage, bundle: aab, versionName: plan.version, track: plan.track,
                                               releaseNotes: plan.releaseNotes, expectedVersionCode: plan.expectedVersionCode),
                                         account: account, commit: commit, log: log)
                    passed?("android")
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    log("✗ Google Play: \(error.localizedDescription)")
                    failures.append("Google Play")
                }
            }
            if !failures.isEmpty { throw HarborError("\(failures.joined(separator: " and ")) failed") }
        }
    }
}

/// Which stores got through a Check, filled in as the job runs. A main-actor
/// class (Sendable, unlike a Binding) so the job's callbacks can update it.
@MainActor @Observable
final class CheckOutcome {
    var passed: Set<String> = []
}
