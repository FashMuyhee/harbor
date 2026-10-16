import Foundation

enum Fmt {
    static func date(_ iso: String?) -> Date? {
        guard let iso else { return nil }
        if let d = try? Date(iso, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return d }
        return try? Date(iso, strategy: .iso8601)
    }

    static func relative(_ date: Date?) -> String {
        guard let date else { return "never" }
        if abs(date.timeIntervalSinceNow) < 60 { return "just now" }
        return date.formatted(.relative(presentation: .named))
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }

    /// `READY_FOR_SALE` → `Ready for sale`
    static func state(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "—" }
        let words = raw.lowercased().split(separator: "_").joined(separator: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    static func shortSHA(_ sha: String?) -> String { sha.map { String($0.prefix(7)) } ?? "—" }
}

struct SemVer: Comparable, CustomStringConvertible, Sendable {
    var major: Int
    var minor: Int
    var patch: Int

    init?(_ s: String) {
        let parts = s.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3, s.split(separator: ".").count == 3 else { return nil }
        (major, minor, patch) = (parts[0], parts[1], parts[2])
    }

    init(_ major: Int, _ minor: Int, _ patch: Int) {
        (self.major, self.minor, self.patch) = (major, minor, patch)
    }

    enum Part: String, CaseIterable, Identifiable { case patch, minor, major; var id: String { rawValue } }

    func bumped(_ part: Part) -> SemVer {
        switch part {
        case .major: SemVer(major + 1, 0, 0)
        case .minor: SemVer(major, minor + 1, 0)
        case .patch: SemVer(major, minor, patch + 1)
        }
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (a: SemVer, b: SemVer) -> Bool {
        (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
    }
}

/// Reads `app.version.json` directly (instant; status.sh may be minutes old).
struct LocalVersionFile: Decodable, Sendable {
    var version: String
    var iosBuildNumber: String
    var androidVersionCode: Int

    private enum CodingKeys: String, CodingKey { case version, iosBuildNumber, androidVersionCode }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(String.self, forKey: .version)
        if let s = try? c.decode(String.self, forKey: .iosBuildNumber) { iosBuildNumber = s }
        else { iosBuildNumber = String(try c.decode(Int.self, forKey: .iosBuildNumber)) }
        if let i = try? c.decode(Int.self, forKey: .androidVersionCode) { androidVersionCode = i }
        else { androidVersionCode = Int(try c.decode(String.self, forKey: .androidVersionCode)) ?? 0 }
    }

    static func read(repoPath: String) -> LocalVersionFile? {
        let url = URL(fileURLWithPath: repoPath).appending(path: "app.version.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LocalVersionFile.self, from: data)
    }
}
