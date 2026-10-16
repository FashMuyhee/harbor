import Foundation
import SwiftData

/// A registered app repo. Secrets live in the Keychain, keyed by `id`; cached
/// status/store data is stored here as raw JSON so the list renders instantly.
@Model
final class Project {
    @Attribute(.unique) var id: UUID
    var name: String
    var repoPath: String
    var iosBundleID: String
    var androidPackage: String
    var ascAppID: String
    var supportsIOS: Bool
    var supportsAndroid: Bool
    /// Firebase Remote Config parameter holding this app's update policy (Phase 7).
    var policyKey: String
    var sortIndex: Int
    var createdAt: Date
    /// App icon relative to the repo (from `expo config`: ios.icon ?? icon).
    var iconPath: String = ""

    var statusJSON: Data?
    var statusFetchedAt: Date?
    var storeJSON: Data?
    var storeFetchedAt: Date?

    init(name: String, repoPath: String, iosBundleID: String = "", androidPackage: String = "",
         ascAppID: String = "", supportsIOS: Bool = true, supportsAndroid: Bool = true,
         policyKey: String = "", sortIndex: Int = 0) {
        self.id = UUID()
        self.name = name
        self.repoPath = repoPath
        self.iosBundleID = iosBundleID
        self.androidPackage = androidPackage
        self.ascAppID = ascAppID
        self.supportsIOS = supportsIOS
        self.supportsAndroid = supportsAndroid
        self.policyKey = policyKey
        self.sortIndex = sortIndex
        self.createdAt = .now
    }

    var repoURL: URL { URL(fileURLWithPath: repoPath, isDirectory: true) }

    var iconURL: URL? {
        let candidates = (iconPath.isEmpty ? [] : [iconPath]) + ["assets/icon.png", "assets/images/icon.png", "assets/icon-light.png"]
        return candidates.lazy
            .map { self.repoURL.appending(path: $0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
    var displayPath: String { (repoPath as NSString).abbreviatingWithTildeInPath }

    func hasScript(_ name: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: repoURL.appending(path: "scripts/\(name)").path)
    }

    var ref: ProjectRef { ProjectRef(self) }
}

/// A Sendable snapshot of the fields services need, so they never hold a model object across awaits.
struct ProjectRef: Sendable, Hashable, Codable {
    var id: UUID
    var name: String
    var repoPath: String
    var ascAppID: String
    var androidPackage: String
    var ios: Bool
    var android: Bool

    init(_ p: Project) {
        id = p.id
        name = p.name
        repoPath = p.repoPath
        ascAppID = p.ascAppID
        androidPackage = p.androidPackage
        ios = p.supportsIOS
        android = p.supportsAndroid
    }
}

enum SidebarItem: Hashable {
    case overview
    case jobs
    case project(UUID)
}
