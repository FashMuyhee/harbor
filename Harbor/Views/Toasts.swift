import Observation
import SwiftUI

/// A short message that floats over the window and goes away on its own.
struct Toast: Identifiable {
    struct Action {
        let title: String
        let perform: @MainActor () -> Void
    }

    let id = UUID()
    let tone: Tone
    let title: String
    var message: String?
    var action: Action?
}

/// Window-wide toasts. Errors stay longer than confirmations, and pointing at
/// a toast keeps it up until the pointer leaves.
@MainActor @Observable
final class ToastCenter {
    private(set) var toasts: [Toast] = []
    @ObservationIgnored private var timers: [UUID: Task<Void, Never>] = [:]

    static let maxVisible = 4

    func show(_ tone: Tone, _ title: String, message: String? = nil, action: Toast.Action? = nil) {
        let toast = Toast(tone: tone, title: title, message: message, action: action)
        withAnimation(.spring(duration: 0.35, bounce: 0.25)) {
            toasts.append(toast)
            if toasts.count > Self.maxVisible { dismiss(toasts[0].id, animated: false) }
        }
        schedule(toast)
    }

    func error(_ title: String, _ error: Error, action: Toast.Action? = nil) {
        show(.danger, title, message: error.localizedDescription, action: action)
    }

    func dismiss(_ id: UUID, animated: Bool = true) {
        timers[id]?.cancel()
        timers[id] = nil
        if animated {
            withAnimation(.smooth(duration: 0.25)) { toasts.removeAll { $0.id == id } }
        } else {
            toasts.removeAll { $0.id == id }
        }
    }

    func hold(_ id: UUID) {
        timers[id]?.cancel()
        timers[id] = nil
    }

    func release(_ id: UUID) {
        guard let toast = toasts.first(where: { $0.id == id }) else { return }
        schedule(toast, delay: 2.5)
    }

    private func schedule(_ toast: Toast, delay: Double? = nil) {
        let seconds = delay ?? (toast.tone == .danger ? 9 : toast.action != nil ? 6 : 3.5)
        timers[toast.id]?.cancel()
        timers[toast.id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.dismiss(toast.id)
        }
    }
}

/// Bottom-trailing stack of toasts, newest at the bottom.
struct ToastHost: View {
    let center: ToastCenter

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(center.toasts) { toast in
                ToastView(toast: toast, center: center)
                    .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity).combined(with: .scale(scale: 0.96)),
                                            removal: .move(edge: .trailing).combined(with: .opacity)))
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .allowsHitTesting(!center.toasts.isEmpty)
    }
}

private struct ToastView: View {
    let toast: Toast
    let center: ToastCenter

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.medium + 2, style: .continuous)
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: toast.tone.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(toast.tone.color)
                .frame(width: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(toast.title)
                    .font(.geist(.callout, .semibold))
                    .foregroundStyle(toast.tone == .danger ? AnyShapeStyle(toast.tone.color) : AnyShapeStyle(.primary))
                if let message = toast.message, !message.isEmpty {
                    Text(message).font(.geist(.caption)).foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let action = toast.action {
                    Button(action.title) {
                        action.perform()
                        center.dismiss(toast.id)
                    }
                    .buttonStyle(.link)
                    .font(.geist(.caption, .semibold))
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 4)
            IconButton("Dismiss", systemImage: "xmark", help: "Dismiss this message") { center.dismiss(toast.id) }
                .padding(.top, -4)
                .padding(.trailing, -6)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(width: 340, alignment: .leading)
        .background(.regularMaterial, in: shape)
        .background(toast.tone.color.opacity(0.06), in: shape)
        .overlay(alignment: .leading) {
            // A coloured edge so the kind of message reads before the words do.
            UnevenRoundedRectangle(topLeadingRadius: Radius.medium + 2, bottomLeadingRadius: Radius.medium + 2, style: .continuous)
                .fill(toast.tone.color)
                .frame(width: 3.5)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(toast.tone.color.opacity(0.3), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
        .onHover { inside in inside ? center.hold(toast.id) : center.release(toast.id) }
    }
}
