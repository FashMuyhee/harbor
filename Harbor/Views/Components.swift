import AppKit
import SwiftUI

// MARK: - Project icon

/// Decoded app icons, keyed by path + modification date so a changed icon reloads.
@MainActor
final class IconCache {
    static let shared = IconCache()
    private var images: [String: NSImage] = [:]

    func image(at url: URL) -> NSImage? {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let key = "\(url.path)|\(modified?.timeIntervalSince1970 ?? 0)"
        if let cached = images[key] { return cached }
        guard let image = NSImage(contentsOf: url) else { return nil }
        images[key] = image
        return image
    }
}

/// The app's own icon in an iOS-style continuous squircle, or a monogram tile.
struct ProjectIconView: View {
    let project: Project
    var size: CGFloat = 40

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        Group {
            if let url = project.iconURL, let image = IconCache.shared.image(at: url) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else {
                MonogramTile(name: project.name, size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
        .shadow(color: .black.opacity(size > 30 ? 0.18 : 0.1), radius: size * 0.08, y: size * 0.04)
    }
}

private struct MonogramTile: View {
    let name: String
    let size: CGFloat

    var body: some View {
        // A stable hue per name, so each project keeps its colour.
        let hue = Double(name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff } % 360) / 360
        LinearGradient(colors: [Color(hue: hue, saturation: 0.55, brightness: 0.85),
                                Color(hue: hue, saturation: 0.7, brightness: 0.55)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                Text(String(name.prefix(1)).uppercased())
                    .font(.geist(size: size * 0.46, .semibold))
                    .foregroundStyle(.white)
            }
    }
}

// MARK: - Cards and tiles

/// A rounded content panel with an optional titled header.
struct Card<Content: View, Accessory: View>: View {
    var title: String?
    var systemImage: String?
    var subtitle: String?
    var tone: Tone
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    init(_ title: String? = nil, systemImage: String? = nil, subtitle: String? = nil, tone: Tone = .accent,
         @ViewBuilder accessory: () -> Accessory = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.subtitle = subtitle
        self.tone = tone
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                HStack(spacing: 10) {
                    if let systemImage { IconBadge(systemImage: systemImage, tone: tone, size: 26) }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.geist(.headline))
                        if let subtitle { Text(subtitle).font(.geist(.caption)).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    accessory
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface()
    }
}

enum Health {
    case live, pending, idle, problem

    var color: Color { tone.color }

    var tone: Tone {
        switch self {
        case .live: .success
        case .pending: .warning
        case .idle: .neutral
        case .problem: .danger
        }
    }

    var label: String {
        switch self {
        case .live: "Live"
        case .pending: "In progress"
        case .idle: "Idle"
        case .problem: "Problem"
        }
    }
}

struct StatusDot: View {
    let health: Health
    var body: some View {
        Circle()
            .fill(health == .idle ? AnyShapeStyle(.tertiary) : AnyShapeStyle(health.color))
            .frame(width: 7, height: 7)
            .shadow(color: health == .idle ? .clear : health.color.opacity(0.6), radius: 3)
    }
}

/// A headline number with a caption, e.g. the App Store's live version.
struct VersionTile: View {
    let title: String
    let value: String
    var detail: String = ""
    var health: Health = .idle
    var systemImage: String = "number"
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 8) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: compact ? 10 : 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(title).font(.geist(.caption, .medium)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 2)
                StatusDot(health: health).help(health.label)
            }
            Text(value)
                .font(.geist(compact ? .title3 : .title2, .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if !detail.isEmpty {
                Text(detail).font(.geist(.caption2, .regular))
                    .foregroundStyle(health == .problem ? AnyShapeStyle(Tone.danger.color) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .help(detail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(compact ? 10 : 14)
        .background(.quaternary.opacity(compact ? 0.35 : 0.3), in: .rect(cornerRadius: Radius.medium, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
            .strokeBorder(health == .problem ? AnyShapeStyle(Tone.danger.color.opacity(0.35)) : AnyShapeStyle(.separator.opacity(0.4)),
                          lineWidth: 0.5))
    }
}

struct PlatformBadges: View {
    let ios: Bool
    let android: Bool

    var body: some View {
        HStack(spacing: 4) {
            if ios { Chip(text: "iOS", systemImage: "apple.logo").help("Ships to the App Store") }
            if android { Chip(text: "Android", systemImage: "smartphone").help("Ships to Google Play") }
        }
    }
}

/// A key/value line inside a Card.
struct InfoRow<Value: View>: View {
    let title: String
    @ViewBuilder var value: Value

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 16)
            value.multilineTextAlignment(.trailing)
        }
        .font(.geist(.callout))
    }
}

extension InfoRow where Value == Text {
    init(_ title: String, _ value: String) {
        self.title = title
        self.value = Text(value)
    }
}

// MARK: - Store summaries shared by cards and the status tab

extension StoreSnapshot {
    /// StoreService phrases missing setup as "Add …"/"Set …"; that isn't a failure.
    private static func notConnected(_ error: String?) -> Bool {
        guard let error else { return false }
        return error.hasPrefix("Add ") || error.hasPrefix("Set ")
    }

    var iosTile: (value: String, detail: String, health: Health) {
        if let ios {
            if let live = ios.live {
                let pending = ios.pending.map { "\($0.versionString) \(Fmt.state($0.state).lowercased())" }
                return (live.versionString, pending ?? Fmt.state(live.state), ios.pending == nil ? .live : .pending)
            }
            if let pending = ios.pending { return ("—", "\(pending.versionString) \(Fmt.state(pending.state).lowercased())", .pending) }
            return ("—", "Not on sale", .idle)
        }
        if Self.notConnected(iosError) { return ("—", "Not connected", .idle) }
        return ("—", iosError ?? "", iosError == nil ? .idle : .problem)
    }

    var playTile: (value: String, detail: String, health: Health) {
        if let play {
            let live = play.filter { $0.live != nil }
            if let production = live.first(where: { $0.track == "production" }), let release = production.live {
                let rollout = release.status == "inProgress" ? " · \(Int((release.userFraction ?? 0) * 100))%" : ""
                return (release.versionName ?? "—", "production · \(release.versionCodes?.joined(separator: ", ") ?? "")\(rollout)",
                        release.status == "completed" ? .live : .pending)
            }
            if let track = live.first, let release = track.live {
                return (release.versionName ?? "—", "\(track.track) only", .pending)
            }
            return ("—", "No releases", .idle)
        }
        if Self.notConnected(playError) { return ("—", "Not connected", .idle) }
        return ("—", playError ?? "", playError == nil ? .idle : .problem)
    }
}

extension PlayRelease {
    /// "58 (2.1.1)" → "2.1.1"; falls back to the release name.
    var versionName: String? {
        if let name, let match = name.firstMatch(of: /\d+\.\d+\.\d+/) { return String(match.output) }
        return name
    }
}
