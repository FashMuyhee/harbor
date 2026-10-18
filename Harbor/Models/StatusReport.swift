import Foundation

/// Decoded output of `scripts/status.sh` (schema 1).
struct StatusReport: Decodable, Sendable {
    var schema: Int
    var generatedAt: String?
    var local: LocalVersion
    var git: GitStatus
    var eas: EASStatus?

    static func decode(_ data: Data) throws -> StatusReport {
        try JSONDecoder().decode(StatusReport.self, from: data)
    }

    struct LocalVersion: Decodable, Sendable {
        var version: String?
        var iosBuildNumber: String?
        var androidVersionCode: Int?
        var error: String?

        var summary: String {
            guard let version else { return error ?? "—" }
            return "\(version) (iOS \(iosBuildNumber ?? "?"), Android \(androidVersionCode.map(String.init) ?? "?"))"
        }
    }

    struct GitStatus: Decodable, Sendable {
        var branch: String
        var head: String
        var dirty: Bool
        var tags: [Tag]
        var releaseBranches: [ReleaseBranch]

        /// Versions that went to the stores, newest first: every release is
        /// tagged vX.Y.Z; release/X.Y.Z only exists once a hotfix needed one.
        var releasedVersions: [String] {
            Array(Set(tags.map(\.version) + releaseBranches.map(\.version)))
                .compactMap { v in SemVer(v).map { (v, $0) } }
                .sorted { $0.1 > $1.1 }
                .map(\.0)
        }

        func isReleased(_ version: String) -> Bool {
            tags.contains { $0.version == version }
        }
    }

    struct Tag: Decodable, Sendable, Hashable {
        var tag: String
        var version: String
        var commit: String?
        var date: String?
    }

    struct ReleaseBranch: Decodable, Sendable, Hashable, Identifiable {
        var branch: String
        var version: String
        var local: String?
        var remote: String?
        var date: String?
        var id: String { branch }
    }

    struct EASStatus: Decodable, Sendable {
        var builds: EASResult<[Build]>
        var updates: EASResult<[Channel]>

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            builds = try c.decodeIfPresent(EASResult<[Build]>.self, forKey: .builds) ?? .missing
            updates = try c.decodeIfPresent(EASResult<[Channel]>.self, forKey: .updates) ?? .missing
        }
        enum CodingKeys: String, CodingKey { case builds, updates }
    }

    struct Build: Decodable, Sendable, Identifiable {
        var id: String
        var platform: String
        var status: String
        var profile: String?
        var channel: String?
        var appVersion: String?
        var buildNumber: String?
        var runtimeVersion: String?
        var commit: String?
        var createdAt: String?
        var completedAt: String?
        var artifact: String?
    }

    struct Channel: Decodable, Sendable, Identifiable {
        var channel: String
        var runtimes: [Runtime]
        var id: String { channel }

        /// Newest update in the channel: status.sh only resolves `createdAt` for
        /// the newest group, so prefer that, else the highest runtime's first.
        var latest: Update? {
            let firsts = runtimes.compactMap(\.updates.first)
            return firsts.first { $0.createdAt != nil } ?? firsts.first
        }
    }

    struct Runtime: Decodable, Sendable, Identifiable {
        var runtimeVersion: String
        var updates: [Update]
        var id: String { runtimeVersion }
    }

    struct Update: Decodable, Sendable, Identifiable {
        var group: String
        var branch: String
        var runtimeVersion: String
        var platforms: [String]
        var rollBackToEmbedded: Bool?
        var message: String
        var age: String?
        var actor: String?
        var createdAt: String?
        var label: String?
        var id: String { group }

        var title: String { label ?? message }
        var ageText: String {
            if let date = Fmt.date(createdAt) { return Fmt.relative(date) }
            return age ?? ""
        }
    }

    var builds: [Build] { if case .value(let b) = eas?.builds { b } else { [] } }
    var channels: [Channel] { if case .value(let c) = eas?.updates { c } else { [] } }

    /// The most recent OTA, preferring the production channel.
    var lastOTA: Update? {
        (channels.first { $0.channel == "production" } ?? channels.first)?.latest
    }
}

/// A status.sh section that is either data, `{"error": "..."}`, or absent (`--no-eas`).
enum EASResult<T: Decodable & Sendable>: Decodable, Sendable {
    case value(T)
    case error(String)
    case missing

    private struct ErrorBox: Decodable { var error: String }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .missing
        } else if let value = try? c.decode(T.self) {
            self = .value(value)
        } else if let box = try? c.decode(ErrorBox.self) {
            self = .error(box.error)
        } else {
            self = .missing
        }
    }

    var errorMessage: String? { if case .error(let e) = self { e } else { nil } }
}

/// The `RESULT_JSON` line printed by `scripts/release.sh`.
struct ReleaseResult: Decodable, Sendable {
    var ok: Bool
    var error: String?
    var dryRun: Bool?
    var previousVersion: String?
    var version: String?
    var iosBuildNumber: String?
    var androidVersionCode: Int?
    var tag: String?
    /// false when the version in app.version.json was released as is (`--bump none`).
    var bumped: Bool?
    var pushed: Bool?
    var preflightProblems: [String]?
    var artifacts: [String: String?]?
    var submit: [String: String]?
    var durationSec: Int?
}

/// The `RESULT_JSON` line printed by `scripts/ota.sh`.
struct OTAResult: Decodable, Sendable {
    var ok: Bool
    var error: String?
    var updates: [Update]
    var preflightProblems: [String]?

    struct Update: Decodable, Sendable {
        var target: String
        var runtimeVersion: String
        var label: String?
        var status: String
        /// match, gitignore-only, mismatch, error, skipped or unchecked.
        var fingerprint: String?
        /// What differs from the store build (Expo fingerprint), when checked.
        var nativeChanges: [NativeChange]?
    }

    /// The runtime main couldn't be published to because it has native changes.
    var blockedCurrentRuntime: String? {
        updates.first { $0.target == "current" && $0.fingerprint == "mismatch" }?.runtimeVersion
    }
}

/// The `RESULT_JSON` line printed by `scripts/promote.sh`.
struct PromoteResult: Decodable, Sendable {
    var ok: Bool
    var error: String?
    var dryRun: Bool
    var from: String
    var to: String
    var fastForward: Bool
    var pushed: Bool
    var lastRelease: String?
    var commits: [Commit]
    /// Whether <to> after the promotion has native changes since lastRelease.
    var native: NativeCheck.Target?
    var conflicts: [String]
    /// "local" or "origin": which copy of each branch was used. Missing from
    /// an older promote.sh.
    var fromSource: String?
    /// Local <from> commits not on origin; pushed before the promotion.
    var fromUnpushed: Int?
    /// Origin <from> commits not in the local branch.
    var fromBehind: Int?
    /// Local <to> commits not on origin; they go out with the promotion.
    var toUnpushed: Int?
    /// Uncommitted changes to tracked files in the checkout.
    var uncommitted: Int?
    var checkedOut: String?

    struct Commit: Decodable, Sendable, Identifiable {
        var sha: String
        var subject: String
        var author: String
        var date: String
        var id: String { sha }
    }
}
