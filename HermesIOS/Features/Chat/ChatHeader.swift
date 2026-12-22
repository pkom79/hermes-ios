import SwiftUI

/// Reads the model (including `transcript.running`, which changes with every streamed flush)
/// and hands plain values to `ChatHeader`. This body is a few property reads; the header itself
/// only re-renders when one of its values actually changes.
struct ChatHeaderContainer: View {
    let model: AppModel
    let compress: () -> Void
    let newChat: () -> Void
    let switchAgent: () -> Void
    let history: () -> Void

    private var activity: String? {
        let transcript = model.transcript
        if transcript.approval != nil { return "Needs your approval" }
        if transcript.clarification != nil || transcript.credential != nil { return "Needs your answer" }
        return transcript.running ? transcript.activity.map { name in transcript.toolSteps.last { $0.name == name }.map { $0.title + "…" } ?? name } ?? "Replying…" : nil
    }

    private var connection: String? {
        guard !model.demo else { return nil }
        return switch model.status {
        case .connected: nil
        case .problem(.signIn): "Signed out · Saved copy"
        case .problem: "Offline · Saved copy"
        case .checking, .connecting: model.status.label
        }
    }

    var body: some View {
        let agent = model.agent?.title ?? "Hermes"
        let title = model.selected?.title ?? ""
        ChatHeader(
            model: model,
            agentTitle: agent, agentName: model.agent?.name ?? model.profile,
            // The agent's own chat has no name worth repeating under the agent's.
            title: title == agent || title == "Bot Chat" ? "" : title,
            demo: model.demo, connection: connection, activity: activity,
            hasConversation: model.selected?.storedID.isEmpty == false,
            actionsDisabled: model.transcript.running || model.sending || model.voiceActive || model.state != .connected,
            compress: compress, newChat: newChat, switchAgent: switchAgent, history: history
        ).equatable()
    }
}

struct ChatHeader: View, Equatable {
    let model: AppModel
    let agentTitle: String
    let agentName: String
    let title: String
    let demo: Bool
    /// Set while the connection needs a word.
    let connection: String?
    /// What the agent is doing, while a reply is running.
    let activity: String?
    let hasConversation: Bool
    let actionsDisabled: Bool
    let compress: () -> Void
    let newChat: () -> Void
    let switchAgent: () -> Void
    let history: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicType

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.title == rhs.title && lhs.connection == rhs.connection && lhs.demo == rhs.demo
            && lhs.agentTitle == rhs.agentTitle && lhs.hasConversation == rhs.hasConversation
            && lhs.actionsDisabled == rhs.actionsDisabled && lhs.agentName == rhs.agentName && lhs.activity == rhs.activity
    }

    var body: some View {
        // The agent on the left, the conversation actions on the right. Everything else lives in the four tabs below.
        Group {
            if dynamicType.isAccessibilitySize {
                // The name keeps a full line, whatever the text size.
                VStack(alignment: .leading, spacing: 4) {
                    agent
                    HStack(spacing: 8) { status.frame(maxWidth: .infinity, alignment: .leading); actions }
                }
            } else {
                HStack(spacing: 8) { agent.frame(maxWidth: .infinity, alignment: .leading); actions }
            }
        }.padding(.horizontal, 14).padding(.top, 6).padding(.bottom, 10)
    }

    @ViewBuilder private var actions: some View {
        if hasConversation {
            AppMenu {
                AppMenuButton("History", systemImage: "clock.arrow.circlepath") { history() }
                AppMenuButton("Create a branch", systemImage: "arrow.triangle.branch") { Task { await model.branchConversation() } }
                AppMenuButton("Summarize this chat", systemImage: "arrow.down.right.and.arrow.up.left") { compress() }
            } label: { HeaderCircleLabel(symbol: "ellipsis") }
                .disabled(actionsDisabled)
                .accessibilityLabel("Chat actions").accessibilityIdentifier("chat-actions")
        }
        Button { Haptics.select(); newChat() } label: { HeaderCircleLabel(symbol: "square.and.pencil", tint: AppTheme.accent) }
            .buttonStyle(.plain).accessibilityLabel("New chat").accessibilityIdentifier("new-chat")
    }

    /// Tap to switch agent. The chat, the activity or the connection is the second line.
    private var agent: some View {
        Button { Haptics.select(); switchAgent() } label: {
            HStack(spacing: 10) {
                AgentAvatar(name: agentName, size: 36)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(agentTitle).font(.headline).lineLimit(dynamicType.isAccessibilitySize ? 2 : 1)
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    if !dynamicType.isAccessibilitySize { status }
                }
            }.padding(.leading, 4).padding(.trailing, 8).frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Change agent: \(agentTitle)").accessibilityValue(spokenStatus).accessibilityIdentifier("switch-profile")
    }

    private var spokenStatus: String { connection ?? activity ?? (demo ? "Demo" : "Connected to Hermes") }

    @ViewBuilder private var status: some View {
        let line = connection ?? activity ?? (title.isEmpty ? (demo ? "Demo" : "Connected") : title)
        HStack(spacing: 5) {
            if connection != nil { Circle().fill(Color.orange).frame(width: 6, height: 6).accessibilityHidden(true) }
            Text(line).lineLimit(1)
        }.font(.caption).foregroundStyle(connection == nil && activity != nil ? AppTheme.accent : .secondary)
            .contentTransition(.opacity).animation(.easeInOut(duration: 0.2), value: line)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenStatus)
            .accessibilityIdentifier("connection-status")
    }
}

private struct HeaderCircleLabel: View {
    let symbol: String
    var tint: Color = .primary
    var body: some View {
        Image(systemName: symbol).font(.system(size: 16, weight: .medium)).foregroundStyle(tint)
            .frame(width: 40, height: 40)
            .background(AppTheme.surface, in: Circle())
            .overlay(Circle().strokeBorder(AppTheme.line))
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}
