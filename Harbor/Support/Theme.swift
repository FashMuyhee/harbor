import AppKit
import CoreText
import SwiftUI

// MARK: - Fonts

/// Geist and Geist Mono ship inside the app (Resources/Fonts, SIL OFL) and are
/// registered for this process at launch; nothing is installed system-wide.
enum BundledFonts {
    static func register() {
        let urls = ["ttf", "otf"].flatMap { ext in
            [nil, "Fonts", "Resources/Fonts"].flatMap { Bundle.main.urls(forResourcesWithExtension: ext, subdirectory: $0) ?? [] }
        }
        for url in Set(urls) {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
}

extension Font {
    /// Harbor's type scale, in Geist. Sizes follow macOS's text styles a touch
    /// larger, since Geist sets slightly smaller than SF at the same point size.
    static func geist(_ style: TextStyle = .body, _ weight: Weight? = nil, mono: Bool = false) -> Font {
        let (size, defaultWeight) = metrics(style)
        return .custom(faceName(weight ?? defaultWeight, mono: mono), size: size, relativeTo: style)
    }

    static func geist(size: CGFloat, _ weight: Weight = .regular, mono: Bool = false) -> Font {
        .custom(faceName(weight, mono: mono), size: size)
    }

    /// Logs, SHAs, paths and bundle IDs.
    static func code(_ style: TextStyle = .caption, _ weight: Weight = .regular) -> Font {
        geist(style, weight, mono: true)
    }

    private static func metrics(_ style: TextStyle) -> (CGFloat, Weight) {
        switch style {
        case .largeTitle: (30, .bold)
        case .title: (23, .bold)
        case .title2: (18, .semibold)
        case .title3: (15.5, .semibold)
        case .headline: (13.5, .semibold)
        case .subheadline: (12, .regular)
        case .callout: (12.5, .regular)
        case .footnote: (11, .regular)
        case .caption: (11, .regular)
        case .caption2: (10, .medium)
        default: (13, .regular)
        }
    }

    private static func faceName(_ weight: Weight, mono: Bool) -> String {
        let face: String
        switch weight {
        case .medium: face = "Medium"
        case .semibold: face = "SemiBold"
        case .bold, .heavy, .black: face = mono ? "SemiBold" : "Bold"
        default: face = "Regular"
        }
        return "\(mono ? "GeistMono" : "Geist")-\(face)"
    }
}

// MARK: - Tones

/// The meaning behind a colour, used by badges, notices, toasts and steps.
enum Tone: Equatable {
    case neutral, accent, success, warning, danger, info

    var color: Color {
        switch self {
        case .neutral: .secondary
        case .accent: .accentColor
        case .success: Color(nsColor: .systemGreen)
        case .warning: Color(nsColor: .systemOrange)
        case .danger: Color(nsColor: .systemRed)
        case .info: Color(nsColor: .systemBlue)
        }
    }

    var symbol: String {
        switch self {
        case .neutral: "circle"
        case .accent: "sparkle"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .danger: "xmark.octagon.fill"
        case .info: "info.circle.fill"
        }
    }
}

enum Radius {
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    static let large: CGFloat = 16
    static let xl: CGFloat = 20
}

// MARK: - Surfaces

/// A raised panel: soft fill, hairline border, faint shadow.
struct SurfaceModifier: ViewModifier {
    var radius: CGFloat = Radius.large
    var padding: CGFloat? = 16
    var highlighted = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .padding(padding ?? 0)
            .background(.background.secondary, in: shape)
            .overlay(shape.strokeBorder(highlighted ? AnyShapeStyle(.tint.opacity(0.55)) : AnyShapeStyle(.separator.opacity(0.7)),
                                        lineWidth: highlighted ? 1 : 0.5))
            .shadow(color: .black.opacity(highlighted ? 0.14 : 0.05), radius: highlighted ? 14 : 4, y: highlighted ? 6 : 2)
    }
}

extension View {
    func surface(radius: CGFloat = Radius.large, padding: CGFloat? = 16, highlighted: Bool = false) -> some View {
        modifier(SurfaceModifier(radius: radius, padding: padding, highlighted: highlighted))
    }
}

// MARK: - Badges and chips

/// An SF Symbol on a tinted rounded square, used to label cards, steps and rows.
struct IconBadge: View {
    let systemImage: String
    var tone: Tone = .accent
    var size: CGFloat = 28

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
        Image(systemName: systemImage)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(tone.color)
            .frame(width: size, height: size)
            .background(tone.color.opacity(0.14), in: shape)
            .overlay(shape.strokeBorder(tone.color.opacity(0.18), lineWidth: 0.5))
    }
}

/// A small capsule label, e.g. a platform, a status or a branch.
struct Chip: View {
    let text: String
    var systemImage: String?
    var tone: Tone = .neutral
    var mono = false

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage { Image(systemName: systemImage).font(.system(size: 9, weight: .bold)) }
            Text(text).font(mono ? .code(.caption2, .medium) : .geist(.caption2, .semibold)).lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .foregroundStyle(tone == .neutral ? AnyShapeStyle(.secondary) : AnyShapeStyle(tone.color))
        .background(tone == .neutral ? AnyShapeStyle(.quaternary.opacity(0.7)) : AnyShapeStyle(tone.color.opacity(0.13)), in: .capsule)
    }
}

// MARK: - Notices

/// An inline banner. Errors are red, warnings amber, tips blue, successes green.
struct Notice<Actions: View>: View {
    let tone: Tone
    let title: String
    var message: String?
    var systemImage: String?
    @ViewBuilder var actions: Actions

    init(_ tone: Tone, _ title: String, message: String? = nil, systemImage: String? = nil,
         @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.tone = tone
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.actions = actions()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage ?? tone.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tone.color)
                .frame(width: 18)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.geist(.callout, .semibold))
                    .foregroundStyle(tone == .danger ? AnyShapeStyle(tone.color) : AnyShapeStyle(.primary))
                if let message, !message.isEmpty {
                    Text(message).font(.geist(.caption)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tone.color.opacity(0.09), in: shape)
        .overlay(shape.strokeBorder(tone.color.opacity(0.28), lineWidth: 0.75))
        .textSelection(.enabled)
    }
}

// MARK: - Icon buttons

/// An icon-only button. The tooltip is required: every bare icon says what it does.
/// A spinner with what's loading, centered in the space it's given. For a
/// spinner beside a control (a toolbar, a row, a Cancel button) use a plain
/// `ProgressView` instead.
struct LoadingView: View {
    let title: String
    var detail: String?

    init(_ title: String, detail: String? = nil) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(spacing: 3) {
                Text(title).font(.geist(.callout, .medium)).foregroundStyle(.secondary)
                if let detail {
                    Text(detail).font(.geist(.caption)).foregroundStyle(.tertiary)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct IconButton: View {
    let label: String
    let systemImage: String
    let help: String
    var tone: Tone = .neutral
    var role: ButtonRole?
    let action: () -> Void
    @State private var hovering = false

    init(_ label: String, systemImage: String, help: String, tone: Tone = .neutral, role: ButtonRole? = nil,
         action: @escaping () -> Void) {
        self.label = label
        self.systemImage = systemImage
        self.help = help
        self.tone = tone
        self.role = role
        self.action = action
    }

    var body: some View {
        Button(role: role, action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .semibold))
                .frame(width: 26, height: 26)
                .foregroundStyle(tone == .neutral ? AnyShapeStyle(hovering ? .primary : .secondary) : AnyShapeStyle(tone.color))
                .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 7, style: .continuous))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(label)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

// MARK: - Headings

/// A page header: big title, a one-line explanation, and trailing actions.
struct PageHeader<Trailing: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var trailing: Trailing

    init(_ title: String, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.geist(.largeTitle))
                if let subtitle { Text(subtitle).font(.geist(.callout)).foregroundStyle(.secondary) }
            }
            Spacer()
            trailing
        }
    }
}

/// A Form section header with an icon and an optional one-line explanation.
struct FormHeader: View {
    let title: String
    let systemImage: String
    var subtitle: String?
    var tone: Tone = .accent

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            IconBadge(systemImage: systemImage, tone: tone, size: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.geist(.headline)).foregroundStyle(.primary)
                if let subtitle { Text(subtitle).font(.geist(.caption)).foregroundStyle(.secondary) }
            }
        }
        .textCase(nil)
        .padding(.bottom, 2)
    }
}

// MARK: - Flow steps

/// Where a step of a guarded flow (configure → preview → run) stands.
enum StepState: Equatable {
    case upcoming, current, running, done, failed, warning
}

struct FlowStep: Identifiable {
    let title: String
    let detail: String
    let systemImage: String
    let state: StepState
    var id: String { title }
}

/// A horizontal progress rail so it's obvious what must happen before Run unlocks.
struct FlowStepper: View {
    let steps: [FlowStep]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                HStack(alignment: .top, spacing: 10) {
                    marker(step, index: index)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title).font(.geist(.callout, .semibold))
                            .foregroundStyle(step.state == .upcoming ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                        Text(step.detail).font(.geist(.caption))
                            .foregroundStyle(step.state == .failed ? AnyShapeStyle(Tone.danger.color) : AnyShapeStyle(.secondary))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 6)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(step.detail)
                if index < steps.count - 1 {
                    Capsule()
                        .fill(step.state == .done ? AnyShapeStyle(Tone.success.color.opacity(0.7)) : AnyShapeStyle(.quaternary))
                        .frame(width: 28, height: 2)
                        .padding(.top, 13)
                        .padding(.trailing, 10)
                }
            }
        }
        .surface(radius: Radius.medium, padding: 14)
        .animation(.smooth(duration: 0.25), value: steps.map(\.state))
    }

    @ViewBuilder
    private func marker(_ step: FlowStep, index: Int) -> some View {
        let tone: Tone = switch step.state {
        case .done: .success
        case .failed: .danger
        case .warning: .warning
        case .current, .running: .accent
        case .upcoming: .neutral
        }
        ZStack {
            Circle().fill(step.state == .upcoming ? AnyShapeStyle(.quaternary.opacity(0.6)) : AnyShapeStyle(tone.color.opacity(0.16)))
            Circle().strokeBorder(step.state == .upcoming ? AnyShapeStyle(.separator) : AnyShapeStyle(tone.color.opacity(0.6)), lineWidth: 1)
            switch step.state {
            case .running: ProgressView().controlSize(.mini)
            case .done: Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(tone.color)
            case .failed: Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(tone.color)
            case .warning: Image(systemName: "exclamationmark").font(.system(size: 11, weight: .bold)).foregroundStyle(tone.color)
            case .current: Image(systemName: step.systemImage).font(.system(size: 11, weight: .semibold)).foregroundStyle(tone.color)
            case .upcoming: Text("\(index + 1)").font(.geist(size: 11, .semibold)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 28, height: 28)
    }
}

// MARK: - Copyable text

/// Monospaced text that copies itself on click, with a toast to confirm.
struct CopyableText: View {
    @Environment(AppModel.self) private var model
    let text: String
    var label: String = "Copied"
    @State private var hovering = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            model.toasts.show(.success, label, message: text)
        } label: {
            HStack(spacing: 4) {
                Text(text).font(.code(.caption)).lineLimit(1).truncationMode(.middle)
                Image(systemName: "doc.on.doc").font(.system(size: 9, weight: .semibold)).opacity(hovering ? 1 : 0)
            }
            .foregroundStyle(.secondary)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Click to copy \(text)")
    }
}
