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
                    .font(.system(size: size * 0.46, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
    }
}

// MARK: - Cards and tiles

/// A rounded content panel with an optional titled header.
struct Card<Content: View, Accessory: View>: View {
    var title: String?
    var systemImage: String?
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    init(_ title: String? = nil, systemImage: String? = nil,
         @ViewBuilder accessory: () -> Accessory = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                HStack(spacing: 6) {
                    if let systemImage {
                        Image(systemName: systemImage).foregroundStyle(.tint)
                    }
                    Text(title).font(.headline)
                    Spacer()
                    accessory
                }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: .rect(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
    }
}

enum Health {
    case live, pending, idle, problem

    var color: Color {
        switch self {
        case .live: .green
        case .pending: .orange
        case .idle: .secondary
        case .problem: .red
        }
    }
}

struct StatusDot: View {
    let health: Health
    var body: some View {
        Circle()
            .fill(health.color)
            .frame(width: 7, height: 7)
            .shadow(color: health == .idle ? .clear : health.color.opacity(0.6), radius: 3)
    }
}

/// A small headline number with a caption, e.g. the App Store's live version.
struct VersionTile: View {
    let title: String
    let value: String
    var detail: String = ""
    var health: Health = .idle
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                StatusDot(health: health)
                Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            Text(value)
                .font(.system(compact ? .body : .title3, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if !detail.isEmpty {
                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(compact ? 9 : 12)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10, style: .continuous))
    }
}

struct PlatformBadges: View {
    let ios: Bool
    let android: Bool

    var body: some View {
        HStack(spacing: 4) {
            if ios { badge("iOS", systemImage: "apple.logo") }
            if android { badge("Android", systemImage: "smartphone") }
        }
    }

    private func badge(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: .capsule)
            .foregroundStyle(.secondary)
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
        .font(.callout)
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
