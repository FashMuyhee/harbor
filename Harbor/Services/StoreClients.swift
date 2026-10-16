import Foundation

// MARK: - Cached store data

struct StoreSnapshot: Codable, Sendable {
    var fetchedAt: Date?
    var ios: IOSStore?
    var iosError: String?
    var play: [PlayTrack]?
    var playError: String?
}

struct IOSStore: Codable, Sendable {
    var versions: [ASCVersion]
    var builds: [ASCBuild]

    static let liveStates: Set<String> = ["READY_FOR_SALE", "READY_FOR_DISTRIBUTION"]

    var live: ASCVersion? { versions.first { Self.liveStates.contains($0.state) } }

    /// A newer version that isn't live yet (in review, waiting, rejected…).
    var pending: ASCVersion? {
        guard let first = versions.first, !Self.liveStates.contains(first.state) else { return nil }
        return first
    }
}

struct ASCVersion: Codable, Sendable, Identifiable {
    var id: String
    var versionString: String
    var appStoreState: String?
    var appVersionState: String?
    var createdDate: String?

    var state: String { appStoreState ?? appVersionState ?? "UNKNOWN" }
}

struct ASCBuild: Codable, Sendable, Identifiable {
    var id: String
    var buildNumber: String
    var version: String?
    var uploadedDate: String?
    var processingState: String?
}

struct PlayTrack: Codable, Sendable, Identifiable {
    var track: String
    var releases: [PlayRelease]?
    var id: String { track }

    /// The release users get: completed, or rolling out.
    var live: PlayRelease? {
        releases?.first { $0.status == "completed" } ?? releases?.first { $0.status == "inProgress" }
    }
}

struct PlayRelease: Codable, Sendable, Hashable {
    var name: String?
    var versionCodes: [String]?
    var status: String?
    var userFraction: Double?

    var summary: String {
        let codes = (versionCodes ?? []).joined(separator: ", ")
        var s = name ?? codes
        if let name, !codes.isEmpty, !name.contains(codes) { s = "\(name) (\(codes))" }
        if status == "inProgress", let f = userFraction { s += " · \(Int(f * 100))%" }
        if let status, status != "completed" { s += " · \(Fmt.state(status))" }
        return s
    }
}

// MARK: - App Store Connect

struct AppStoreConnectClient {
    var credentials: ASCCredentials

    private func token() throws -> String {
        let now = Int(Date().timeIntervalSince1970)
        return try JWT.es256(
            keyID: credentials.keyID,
            claims: ["iss": credentials.issuerID, "iat": now, "exp": now + 15 * 60, "aud": "appstoreconnect-v1"],
            p8PEM: credentials.privateKeyPEM)
    }

    private func get(_ path: String, _ query: [String: String]) async throws -> Data {
        try await send("GET", path, query: query)
    }

    /// One App Store Connect API call; `body` is JSON:API (`{"data": …}`).
    func send(_ method: String, _ path: String, query: [String: String] = [:], body: [String: Any]? = nil) async throws -> Data {
        var components = URLComponents(string: "https://api.appstoreconnect.apple.com/v1/\(path)")!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(try token())", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            struct Errors: Decodable { struct E: Decodable { var title: String?; var detail: String? }; var errors: [E] }
            let detail = (try? JSONDecoder().decode(Errors.self, from: data))?.errors
                .map { [$0.title, $0.detail].compactMap(\.self).joined(separator: ": ") }.joined(separator: "; ")
            throw HarborError("App Store Connect \(method) \(path): HTTP \(status)\(detail.map { " — \($0)" } ?? "")")
        }
        return data
    }

    func fetch(appID: String) async throws -> IOSStore {
        struct Versions: Decodable {
            struct Item: Decodable {
                var id: String
                struct A: Decodable { var versionString: String; var appStoreState: String?; var appVersionState: String?; var createdDate: String? }
                var attributes: A
            }
            var data: [Item]
        }
        struct Builds: Decodable {
            struct Item: Decodable {
                var id: String
                struct A: Decodable { var version: String; var uploadedDate: String?; var processingState: String? }
                var attributes: A
                struct R: Decodable { struct P: Decodable { struct D: Decodable { var id: String }; var data: D? }; var preReleaseVersion: P? }
                var relationships: R?
            }
            struct Included: Decodable {
                var id: String
                var type: String
                struct A: Decodable { var version: String? }
                var attributes: A?
            }
            var data: [Item]
            var included: [Included]?
        }

        async let versionsData = get("apps/\(appID)/appStoreVersions", [
            "limit": "5",
            "filter[platform]": "IOS",
            "fields[appStoreVersions]": "versionString,appStoreState,appVersionState,createdDate",
        ])
        async let buildsData = get("builds", [
            "filter[app]": appID,
            "sort": "-uploadedDate",
            "limit": "5",
            "fields[builds]": "version,uploadedDate,processingState,preReleaseVersion",
            "include": "preReleaseVersion",
            "fields[preReleaseVersions]": "version",
        ])

        let versions = try JSONDecoder().decode(Versions.self, from: try await versionsData)
        let builds = try JSONDecoder().decode(Builds.self, from: try await buildsData)
        let preRelease = Dictionary((builds.included ?? []).filter { $0.type == "preReleaseVersions" }
            .map { ($0.id, $0.attributes?.version) }, uniquingKeysWith: { a, _ in a })

        return IOSStore(
            versions: versions.data.map {
                ASCVersion(id: $0.id, versionString: $0.attributes.versionString,
                           appStoreState: $0.attributes.appStoreState, appVersionState: $0.attributes.appVersionState,
                           createdDate: $0.attributes.createdDate)
            },
            builds: builds.data.map { b in
                ASCBuild(id: b.id, buildNumber: b.attributes.version,
                         version: b.relationships?.preReleaseVersion?.data.flatMap { preRelease[$0.id] ?? nil },
                         uploadedDate: b.attributes.uploadedDate, processingState: b.attributes.processingState)
            })
    }
}

// MARK: - Google Play Developer API

struct GooglePlayClient {
    var account: PlayServiceAccount

    func accessToken() async throws -> String {
        let tokenURI = account.token_uri ?? "https://oauth2.googleapis.com/token"
        let now = Int(Date().timeIntervalSince1970)
        let assertion = try JWT.rs256(claims: [
            "iss": account.client_email,
            "scope": "https://www.googleapis.com/auth/androidpublisher",
            "aud": tokenURI,
            "iat": now,
            "exp": now + 3600,
        ], privateKeyPEM: account.private_key)

        var request = URLRequest(url: URL(string: tokenURI)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=\(assertion)".utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        struct Token: Decodable { var access_token: String }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let token = try? JSONDecoder().decode(Token.self, from: data) else {
            throw HarborError("Google OAuth failed: \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        return token.access_token
    }

    /// One Play Developer API call. POSTs without a body send `{}`.
    func call(_ method: String, _ path: String, token: String, body: [String: Any]? = nil) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://androidpublisher.googleapis.com/androidpublisher/v3/\(path)")!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else if method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("{}".utf8)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            struct GError: Decodable {
                struct E: Decodable { var message: String?; var status: String?; struct D: Decodable { var reason: String? }; var errors: [D]? }
                var error: E
            }
            let e = (try? JSONDecoder().decode(GError.self, from: data))?.error
            let reason = e?.errors?.compactMap(\.reason).first ?? e?.status
            throw HarborError("Play API HTTP \(status)\(reason.map { " (\($0))" } ?? "")\(e?.message.map { " — \($0)" } ?? "")")
        }
        return data
    }

    /// Read-only: open an edit, list tracks, delete the edit. Never commits.
    func tracks(packageName: String) async throws -> [PlayTrack] {
        let token = try await accessToken()
        let app = "applications/\(packageName)"
        struct Edit: Decodable { var id: String }
        let edit = try JSONDecoder().decode(Edit.self, from: try await call("POST", "\(app)/edits", token: token))
        do {
            struct Tracks: Decodable { var tracks: [PlayTrack]? }
            let tracks = try JSONDecoder().decode(Tracks.self, from: try await call("GET", "\(app)/edits/\(edit.id)/tracks", token: token))
            _ = try? await call("DELETE", "\(app)/edits/\(edit.id)", token: token)
            return tracks.tracks ?? []
        } catch {
            _ = try? await call("DELETE", "\(app)/edits/\(edit.id)", token: token)
            throw error
        }
    }
}
