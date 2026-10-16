import Foundation

/// Moves a build that's already in the stores to production: Play by copying
/// the release from one track to another, iOS by submitting the App Store
/// version for review. With `commit: false` both only read and report what
/// they would do (Play still validates the edit, then discards it).
enum StorePromotion {
    typealias Log = @MainActor (String) -> Void

    // MARK: Google Play

    struct PlayRequest: Sendable {
        var packageName: String
        var versionCode: String
        var versionName: String
        var fromTrack = "internal"
        var toTrack = "production"
        var releaseNotes: String
    }

    static func promotePlay(_ r: PlayRequest, account: PlayServiceAccount, commit: Bool, log: Log) async throws {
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

        struct Track: Decodable {
            struct Release: Decodable {
                var name: String?
                var versionCodes: [String]?
                var status: String?
                var releaseNotes: [Note]?
            }
            struct Note: Codable { var language: String; var text: String }
            var releases: [Release]?
        }
        let from = try JSONDecoder().decode(Track.self, from: try await client.call("GET", "\(app)/edits/\(edit.id)/tracks/\(r.fromTrack)", token: token))
        guard let source = from.releases?.first(where: { $0.versionCodes?.contains(r.versionCode) == true }) else {
            let found = (from.releases ?? []).flatMap { $0.versionCodes ?? [] }
            throw HarborError("versionCode \(r.versionCode) isn't on the \(r.fromTrack) track (found: \(found.isEmpty ? "none" : found.joined(separator: ", "))).")
        }
        await log("✓ Play: versionCode \(r.versionCode) is on \(r.fromTrack) (\(source.name ?? r.versionName), \(source.status ?? "?"))")

        let to = try? JSONDecoder().decode(Track.self, from: try await client.call("GET", "\(app)/edits/\(edit.id)/tracks/\(r.toTrack)", token: token))
        let current = to?.releases?.first { $0.status == "completed" || $0.status == "inProgress" }
        await log("  \(r.toTrack) now: \(current.map { "\($0.name ?? "?") (\(($0.versionCodes ?? []).joined(separator: ", ")))" } ?? "nothing")")
        if current?.versionCodes?.contains(r.versionCode) == true {
            throw HarborError("versionCode \(r.versionCode) is already on \(r.toTrack).")
        }

        struct Details: Decodable { var defaultLanguage: String? }
        let language = (try? JSONDecoder().decode(Details.self, from: try await client.call("GET", "\(app)/edits/\(edit.id)/details", token: token)))?.defaultLanguage ?? "en-US"
        let notes = r.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        var release: [String: Any] = ["name": r.versionName, "versionCodes": [r.versionCode], "status": "completed"]
        if !notes.isEmpty {
            release["releaseNotes"] = [["language": language, "text": String(notes.prefix(500))]]
        } else if let existing = source.releaseNotes, !existing.isEmpty {
            release["releaseNotes"] = existing.map { ["language": $0.language, "text": $0.text] }
        }
        _ = try await client.call("PUT", "\(app)/edits/\(edit.id)/tracks/\(r.toTrack)", token: token,
                                  body: ["track": r.toTrack, "releases": [release]])
        await log("✓ Play: \(r.toTrack) set to \(r.versionName) (\(r.versionCode)), 100%, notes in \(language)\(notes.isEmpty ? " (none given)" : "")")
        _ = try await client.call("POST", "\(app)/edits/\(edit.id):validate", token: token)
        await log("✓ Play: edit validated")

        if commit {
            _ = try await client.call("POST", "\(app)/edits/\(edit.id):commit", token: token)
            committed = true
            await log("✓ Play: committed. \(r.versionName) is rolling out to \(r.toTrack) (Google may review it first).")
        } else {
            await log("Check only: edit discarded, nothing changed on Play.")
        }
    }

    // MARK: App Store

    struct AppStoreRequest: Sendable {
        var appID: String
        var version: String
        var buildNumber: String
        var whatsNew: String
        /// AFTER_APPROVAL releases as soon as Apple approves; MANUAL waits for you.
        var releaseType = "AFTER_APPROVAL"
    }

    static let editableStates: Set<String> = ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED"]

    static func submitAppStore(_ r: AppStoreRequest, credentials: ASCCredentials, commit: Bool, log: Log) async throws {
        let asc = AppStoreConnectClient(credentials: credentials)
        struct List<A: Decodable>: Decodable {
            struct Item: Decodable { var id: String; var attributes: A? }
            var data: [Item]
        }
        struct One: Decodable { struct Item: Decodable { var id: String }; var data: Item }

        // 1. The build.
        struct BuildA: Decodable { var version: String; var processingState: String?; var expired: Bool?; var usesNonExemptEncryption: Bool? }
        let builds = try JSONDecoder().decode(List<BuildA>.self, from: try await asc.send("GET", "builds", query: [
            "filter[app]": r.appID, "filter[version]": r.buildNumber, "filter[preReleaseVersion.version]": r.version,
            "fields[builds]": "version,processingState,expired,usesNonExemptEncryption", "limit": "1",
        ]))
        guard let build = builds.data.first, let b = build.attributes else {
            throw HarborError("No build \(r.buildNumber) of \(r.version) in App Store Connect yet.")
        }
        guard b.processingState == "VALID", b.expired != true else {
            throw HarborError("Build \(r.buildNumber) is \(b.processingState ?? "unknown")\(b.expired == true ? ", expired" : ""); wait until it's VALID.")
        }
        if b.usesNonExemptEncryption == nil {
            throw HarborError("Build \(r.buildNumber) has no export-compliance answer; set it in App Store Connect first.")
        }
        await log("✓ App Store: build \(r.version) (\(r.buildNumber)) is VALID")

        // 2. The App Store version: reuse an editable one, else create it.
        struct VersionA: Decodable { var versionString: String; var appStoreState: String?; var appVersionState: String? }
        let versions = try JSONDecoder().decode(List<VersionA>.self, from: try await asc.send("GET", "apps/\(r.appID)/appStoreVersions", query: [
            "filter[platform]": "IOS", "limit": "10", "fields[appStoreVersions]": "versionString,appStoreState,appVersionState",
        ]))
        func state(_ v: List<VersionA>.Item) -> String { v.attributes?.appVersionState ?? v.attributes?.appStoreState ?? "UNKNOWN" }
        let existing = versions.data.first { $0.attributes?.versionString == r.version }
        if let existing, !editableStates.contains(state(existing)) {
            throw HarborError("App Store version \(r.version) is already \(Fmt.state(state(existing))); nothing to submit.")
        }
        if existing == nil, let other = versions.data.first(where: { editableStates.contains(state($0)) }) {
            throw HarborError("Version \(other.attributes?.versionString ?? "?") is still being prepared in App Store Connect; finish or delete it first.")
        }

        let notes = r.whatsNew.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !notes.isEmpty else { throw HarborError("What's New is required for an App Store update.") }

        guard commit else {
            await log(existing == nil ? "  would create App Store version \(r.version)" : "  would reuse App Store version \(r.version) (\(Fmt.state(state(existing!))))")
            await log("  would attach build \(r.buildNumber), set What's New for every language, release \(r.releaseType == "MANUAL" ? "manually" : "automatically after approval")")
            await log("  would submit \(r.version) for App Review")
            await log("Check only: nothing changed in App Store Connect.")
            return
        }

        let versionID: String
        if let existing {
            versionID = existing.id
            _ = try await asc.send("PATCH", "appStoreVersions/\(versionID)", body: ["data": [
                "type": "appStoreVersions", "id": versionID, "attributes": ["releaseType": r.releaseType],
            ]])
            await log("✓ App Store: reusing version \(r.version)")
        } else {
            let created = try JSONDecoder().decode(One.self, from: try await asc.send("POST", "appStoreVersions", body: ["data": [
                "type": "appStoreVersions",
                "attributes": ["platform": "IOS", "versionString": r.version, "releaseType": r.releaseType],
                "relationships": ["app": ["data": ["type": "apps", "id": r.appID]]],
            ]]))
            versionID = created.data.id
            await log("✓ App Store: created version \(r.version)")
        }

        // 3. Build, then What's New for every localization.
        _ = try await asc.send("PATCH", "appStoreVersions/\(versionID)/relationships/build",
                               body: ["data": ["type": "builds", "id": build.id]])
        await log("✓ App Store: attached build \(r.buildNumber)")
        struct LocA: Decodable { var locale: String }
        let locs = try JSONDecoder().decode(List<LocA>.self, from: try await asc.send("GET", "appStoreVersions/\(versionID)/appStoreVersionLocalizations",
                                                                                       query: ["fields[appStoreVersionLocalizations]": "locale"]))
        for loc in locs.data {
            _ = try await asc.send("PATCH", "appStoreVersionLocalizations/\(loc.id)", body: ["data": [
                "type": "appStoreVersionLocalizations", "id": loc.id, "attributes": ["whatsNew": String(notes.prefix(4000))],
            ]])
        }
        await log("✓ App Store: What's New set (\(locs.data.compactMap { $0.attributes?.locale }.joined(separator: ", ")))")

        // 4. Submit: reuse an open review submission, else start one.
        struct SubA: Decodable { var state: String? }
        let open = try JSONDecoder().decode(List<SubA>.self, from: try await asc.send("GET", "reviewSubmissions", query: [
            "filter[app]": r.appID, "filter[platform]": "IOS", "filter[state]": "READY_FOR_REVIEW",
        ]))
        let submissionID: String
        if let first = open.data.first {
            submissionID = first.id
        } else {
            submissionID = try JSONDecoder().decode(One.self, from: try await asc.send("POST", "reviewSubmissions", body: ["data": [
                "type": "reviewSubmissions", "attributes": ["platform": "IOS"],
                "relationships": ["app": ["data": ["type": "apps", "id": r.appID]]],
            ]])).data.id
        }
        _ = try await asc.send("POST", "reviewSubmissionItems", body: ["data": [
            "type": "reviewSubmissionItems",
            "relationships": [
                "reviewSubmission": ["data": ["type": "reviewSubmissions", "id": submissionID]],
                "appStoreVersion": ["data": ["type": "appStoreVersions", "id": versionID]],
            ],
        ]])
        _ = try await asc.send("PATCH", "reviewSubmissions/\(submissionID)", body: ["data": [
            "type": "reviewSubmissions", "id": submissionID, "attributes": ["submitted": true],
        ]])
        await log("✓ App Store: \(r.version) submitted for review; it releases \(r.releaseType == "MANUAL" ? "when you release it" : "automatically once approved").")
    }
}
