import SwiftUI

/// Under a message Hermes has not confirmed: what happened, and what can be done about it.
/// Nothing here runs by itself. A retry reuses the message's saved ID, so Hermes never runs it twice.
struct MessageDelivery: View {
    let message: ChatMessage
    let model: AppModel
    @State private var discarding = false

    private var ready: Bool { model.state == .connected && !model.opening && !model.sending && model.openingProfile == nil }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            switch message.delivery {
            case .confirmed: EmptyView()
            case .sending: note("Sending…")
            case .uncertain:
                note(model.state == .connected ? "Checking whether Hermes received this…" : "Not confirmed yet. Checking when Hermes reconnects.")
            case .failed:
                note("Not received" + (message.problem.map { ". " + $0 } ?? ""), "exclamationmark.circle", strong: true)
                HStack(spacing: 20) {
                    Button("Retry") { Task { await model.retry(message.id) } }.disabled(!ready).accessibilityIdentifier("message-retry")
                    edit; discard
                }.buttonStyle(MessageActionStyle())
            case .waiting:
                if message.needsConfirmation(), let written = message.createdAt {
                    note("Written \(written.formatted(.relative(presentation: .named))). Send it now?", "clock", strong: true)
                    HStack(spacing: 20) {
                        Button("Send") { Task { await model.retry(message.id) } }.disabled(!ready).accessibilityIdentifier("message-send")
                        edit; discard
                    }.buttonStyle(MessageActionStyle())
                } else {
                    note("Sends when Hermes reconnects", "clock")
                    HStack(spacing: 20) { edit; discard }.buttonStyle(MessageActionStyle())
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain).accessibilityIdentifier("message-" + message.delivery.rawValue)
        .appConfirm("Discard this message?", isPresented: $discarding) {
            Button("Discard", role: .destructive) { model.discardUnsent(message.id) }
        } message: { Text("Hermes hasn’t received it.") }
    }

    private var edit: some View { Button("Edit") { model.editUnsent(message.id) }.accessibilityIdentifier("message-edit") }
    private var discard: some View { Button("Discard") { discarding = true }.accessibilityIdentifier("message-discard") }

    private func note(_ text: String, _ icon: String? = nil, strong: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if let icon { Image(systemName: icon).accessibilityHidden(true) }
            Text(text).multilineTextAlignment(.trailing)
        }.font(.caption).foregroundStyle(strong ? AppTheme.accent : .secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct MessageActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.weight(.medium)).foregroundStyle(AppTheme.accent)
            .frame(minHeight: 44).contentShape(Rectangle())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.6 : 1)
    }
}

/// A line from Hermes about the conversation, between two messages.
struct ConversationNote: View {
    var body: some View {
        Label("This reply didn’t finish. Some actions may already have happened. Check before asking again.", systemImage: "exclamationmark.triangle")
            .font(.caption).foregroundStyle(.secondary)
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(AppTheme.line))
            .accessibilityIdentifier("conversation-note")
    }
}
