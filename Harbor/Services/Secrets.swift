import Foundation
import Security

/// Generic-password items in the login keychain, all under one service name.
enum Keychain {
    static let service = "com.fashmuyhee.Harbor"

    static func read(_ account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        adopt(data, account: account)
        return data
    }

    /// Bump when Harbor's signing certificate changes.
    private static let signingGeneration = 1
    private static let ownedKey = "keychainOwned.\(signingGeneration)"
    private static var owned: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: ownedKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: ownedKey) }
    }

    /// The login keychain lets the app that created an item read it without
    /// asking, matched by code signature. Items made by an older (ad-hoc)
    /// build ask on every launch, so once we've been allowed to read one,
    /// re-create it: this signature then owns it and the prompts stop.
    private static func adopt(_ data: Data, account: String) {
        guard !owned.contains(account) else { return }
        try? write(data, account: account)
    }

    static func write(_ data: Data, account: String) throws {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // An update keeps an old build's item, and its access list, so re-create
        // items this signature doesn't own yet.
        if !owned.contains(account) { SecItemDelete(match as CFDictionary) }
        var status = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = match
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "Harbor: \(account)"
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw HarborError("Keychain write failed: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")")
        }
        owned.insert(account)
    }

    static func delete(_ account: String) {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(match as CFDictionary)
    }
}

/// Per-project secrets (the ASC key and Play service account differ per app)
/// plus the global `EXPO_TOKEN`.
enum Secret: String, CaseIterable, Sendable {
    case ascKeyID, ascIssuerID, ascPrivateKey, playServiceAccount

    func account(_ projectID: UUID) -> String { "project.\(projectID.uuidString).\(rawValue)" }

    func read(_ projectID: UUID) -> String? {
        Keychain.read(account(projectID)).flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    func write(_ value: String?, _ projectID: UUID) throws {
        if let value, !value.isEmpty {
            try Keychain.write(Data(value.utf8), account: account(projectID))
        } else {
            Keychain.delete(account(projectID))
        }
    }

    static let expoTokenAccount = "global.expoToken"
    static var expoToken: String? {
        Keychain.read(expoTokenAccount).flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func deleteAll(_ projectID: UUID) {
        allCases.forEach { Keychain.delete($0.account(projectID)) }
    }
}

struct ASCCredentials: Sendable {
    var keyID: String
    var issuerID: String
    var privateKeyPEM: String

    static func load(_ projectID: UUID) -> ASCCredentials? {
        guard let id = Secret.ascKeyID.read(projectID),
              let issuer = Secret.ascIssuerID.read(projectID),
              let pem = Secret.ascPrivateKey.read(projectID) else { return nil }
        return ASCCredentials(keyID: id, issuerID: issuer, privateKeyPEM: pem)
    }
}

struct PlayServiceAccount: Decodable, Sendable {
    var client_email: String
    var private_key: String
    var private_key_id: String?
    var token_uri: String?

    static func parse(_ json: String) throws -> PlayServiceAccount {
        do {
            return try JSONDecoder().decode(PlayServiceAccount.self, from: Data(json.utf8))
        } catch {
            throw HarborError("Not a Google service-account JSON (needs client_email and private_key).")
        }
    }

    static func load(_ projectID: UUID) -> PlayServiceAccount? {
        Secret.playServiceAccount.read(projectID).flatMap { try? parse($0) }
    }
}

/// Replaces secret values with a placeholder before a log line is stored or shown.
struct Redactor: Sendable {
    private var needles: [String] = []

    mutating func add(_ secret: String?) {
        guard let secret else { return }
        // Multi-line keys: redact each substantial line, since logs are line-based.
        for part in secret.split(whereSeparator: \.isNewline).map(String.init) + [secret]
        where part.count >= 8 && !part.hasPrefix("-----") {
            needles.append(part.trimmingCharacters(in: .whitespaces))
        }
    }

    func apply(_ line: String) -> String {
        needles.reduce(line) { $0.replacingOccurrences(of: $1, with: "••••••") }
    }
}

/// The environment a script runs with: a small whitelist from Harbor's own
/// environment (zsh -l rebuilds PATH from /etc/zprofile and ~/.zprofile, so a
/// Finder launch and an Xcode launch behave the same), plus secrets as env vars
/// and 0600 temp key files that are deleted when the job ends.
struct JobEnvironment {
    var variables: [String: String]
    var redactor = Redactor()
    var tempDirectory: URL?

    func cleanup() {
        if let tempDirectory { try? FileManager.default.removeItem(at: tempDirectory) }
    }

    static func base() -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var env: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "SHELL", "LANG", "TMPDIR", "SSH_AUTH_SOCK", "__CF_USER_TEXT_ENCODING"] {
            env[key] = inherited[key]
        }
        for (key, value) in inherited where key.hasPrefix("LC_") { env[key] = value }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["TERM"] = "dumb"
        env["NO_COLOR"] = "1"
        env["FORCE_COLOR"] = "0"
        env["HARBOR"] = "1"
        if let token = Secret.expoToken { env["EXPO_TOKEN"] = token }
        return env
    }

    static func prepare(projectID: UUID, extra: [String: String] = [:]) throws -> JobEnvironment {
        var job = JobEnvironment(variables: base())
        job.redactor.add(job.variables["EXPO_TOKEN"])
        let fm = FileManager.default

        func tempDir() throws -> URL {
            if let dir = job.tempDirectory { return dir }
            let dir = fm.temporaryDirectory.appending(path: "harbor-\(UUID().uuidString)", directoryHint: .isDirectory)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            job.tempDirectory = dir
            return dir
        }
        func writeKey(_ name: String, _ contents: String) throws -> String {
            let url = try tempDir().appending(path: name)
            guard fm.createFile(atPath: url.path, contents: Data(contents.utf8), attributes: [.posixPermissions: 0o600]) else {
                throw HarborError("Couldn't write a temporary key file.")
            }
            return url.path
        }

        do {
            if let asc = ASCCredentials.load(projectID) {
                job.variables["EXPO_ASC_API_KEY_PATH"] = try writeKey("AuthKey_\(asc.keyID).p8", asc.privateKeyPEM)
                job.variables["EXPO_ASC_KEY_ID"] = asc.keyID
                job.variables["EXPO_ASC_ISSUER_ID"] = asc.issuerID
                job.redactor.add(asc.keyID)
                job.redactor.add(asc.issuerID)
                job.redactor.add(asc.privateKeyPEM)
            }
            if let json = Secret.playServiceAccount.read(projectID) {
                job.variables["GOOGLE_SERVICE_ACCOUNT_KEY_PATH"] = try writeKey("play-service-account.json", json)
                if let account = try? PlayServiceAccount.parse(json) {
                    job.redactor.add(account.private_key)
                    job.redactor.add(account.private_key_id)
                }
            }
        } catch {
            job.cleanup()
            throw error
        }
        job.variables.merge(extra) { _, new in new }
        return job
    }
}

struct HarborError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
