import SwiftUI

/// The only chat view that reads `model.transcript`, so the only one invalidated by each stream
/// flush. Its body slices the transcript into small Equatable values: settled history, the
/// streaming message, activity, tools and request cards. Unchanged pieces skip their bodies.
struct ChatTranscriptView: View {
    let model: AppModel
    @Binding var pinnedToBottom: Bool
    @Binding var bottomVisible: Bool
    @Binding var toolsExpanded: Bool
    let suggest: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Not observed: drag state and scroll throttling must not re-render anything.
    @State private var follower = ScrollFollower()

    var body: some View {
        let transcript = model.transcript
        if transcript.messages.isEmpty && transcript.approval == nil && transcript.clarification == nil && transcript.credential == nil {
            // Opening a conversation with nothing cached: its shape, not the welcome suggestions.
            if model.opening && model.selected != nil { SkeletonBubbles() }
            else { EmptyChatView(model: model, suggest: suggest) }
        } else {
            messages(transcript)
        }
    }

    private func messages(_ transcript: Transcript) -> some View {
        let agent = model.agent?.title ?? "Hermes"
        // The streamed message is rendered on its own; the history before it then compares equal
        // on every flush and the 500-row ForEach is not diffed again.
        let live = transcript.messages.last.flatMap { $0.streaming ? $0 : nil }
        let history = live == nil ? transcript.messages : Array(transcript.messages.dropLast())
        return GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 27) {
                        LazyVStack(alignment: .leading, spacing: 27) {
                            MessageHistory(messages: history, agent: agent, profileName: model.profile, model: model)
                            // Its own identity namespace: reusing the message id here would make the
                            // lazy stack keep this row once the message settles into the history, and
                            // a completed turn recovered in one batch would stay at its first token.
                            if let live { MessageView(message: live, agent: agent, profileName: model.profile).equatable().id("live:" + live.id) }
                            if let activity = transcript.activity, transcript.running, transcript.approval == nil, transcript.clarification == nil, transcript.credential == nil {
                                ActivityRow(
                                    title: activityTitle(activity, steps: transcript.toolSteps),
                                    sending: model.sending,
                                    connected: model.state == .connected,
                                    // Same rule as Transcript.isWaitingForResponse(at:), evaluated once
                                    // per change; the row's timeline only compares dates.
                                    waitingFrom: transcript.isWaitingForResponse(at: .distantFuture)
                                        ? transcript.lastActivityAt.addingTimeInterval(15) : nil
                                ).equatable()
                            }
                            if !transcript.toolSteps.isEmpty {
                                ToolActivityView(steps: transcript.toolSteps, expanded: toolsExpanded) { toolsExpanded.toggle() }.equatable()
                            }
                            if let failure = transcript.failure, !failure.isEmpty {
                                Label(failure, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(AppTheme.accent)
                            }
                            if let approval = transcript.approval {
                                ApprovalCard(payload: approval, agent: agent, model: model).equatable().id(approval["rpc_id"].string + approval["request_id"].string)
                            } else if let expired = transcript.expiredApproval {
                                ExpiredApprovalCard(command: expired["command"].string) { model.transcript.expiredApproval = nil }
                            }
                            if let clarification = transcript.clarification, ClarificationCard.hasPendingQuestions(clarification) {
                                ClarificationCard(payload: clarification, agent: agent, model: model).equatable().id(clarification["rpc_id"].string + clarification["request_id"].string)
                            }
                            if let credential = transcript.credential {
                                CredentialCard(payload: credential, agent: agent, model: model).equatable().id(credential["rpc_id"].string + credential["request_id"].string)
                            }
                        }
                        // Outside the lazy stack so it always reports its position, even far from the end.
                        Color.clear.frame(height: 1).id("bottom").background(GeometryReader { marker in
                            Color.clear.preference(key: BottomPreference.self, value: marker.frame(in: .named("chat-scroll")).maxY)
                        })
                    }.padding(.horizontal, 26).padding(.top, 14).padding(.bottom, 20).frame(maxWidth: 720).frame(maxWidth: .infinity)
                }
                .coordinateSpace(name: "chat-scroll")
                .scrollDismissesKeyboard(.interactively)
                .chatScrollAnchors()
                .simultaneousGesture(DragGesture(minimumDistance: 5)
                    .onChanged { value in
                        guard abs(value.translation.height) > abs(value.translation.width) else { return }
                        follower.dragging = true
                        if value.translation.height > 5, pinnedToBottom { pinnedToBottom = false }
                    }
                    .onEnded { _ in
                        follower.dragging = false
                        if bottomVisible, !pinnedToBottom { pinnedToBottom = true }
                    })
                .onPreferenceChange(BottomPreference.self) { y in
                    bottomMoved(y, height: geo.size.height, proxy: proxy)
                }
                .onChange(of: transcript.messages.count) { _, _ in
                    if pinnedToBottom {
                        follower.didScroll()
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !pinnedToBottom {
                        RoundButton(symbol: "arrow.down", label: "Latest message") {
                            pinnedToBottom = true
                            follower.didScroll()
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
                        }.padding(18)
                    }
                }
            }
        }
    }

    /// Runs after layout whenever the end marker moves. State is written only when a value
    /// flips, and following the stream goes through one throttled scroll (at most one per
    /// stream flush) instead of scrolling from both layout and text changes.
    private func bottomMoved(_ y: CGFloat, height: CGFloat, proxy: ScrollViewProxy) {
        let visible = y <= height + 55
        if bottomVisible != visible { bottomVisible = visible }
        var pinned = pinnedToBottom
        if !follower.dragging, visible, !pinned { pinnedToBottom = true; pinned = true }
        guard pinned, !follower.dragging, y > height + 1 else { return }
        follower.follow { [pinnedBinding = $pinnedToBottom] in
            if pinnedBinding.wrappedValue { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private func activityTitle(_ activity: String, steps: [Transcript.ToolStep]) -> String {
        guard let step = steps.last(where: { $0.name == activity }) else { return activity }
        return step.title + "…"
    }
}

/// Coalesces follow-the-stream scrolls to the stream's flush cadence (~30 fps).
@MainActor final class ScrollFollower {
    var dragging = false
    private var scheduled = false
    private var last = Date.distantPast
    private static let interval: TimeInterval = 1.0 / 30

    func didScroll() { last = Date() }

    func follow(_ scroll: @escaping @MainActor () -> Void) {
        guard !scheduled else { return }
        scheduled = true
        let wait = max(0, Self.interval - Date().timeIntervalSince(last))
        Task { @MainActor [weak self] in
            // Never scroll from inside the layout pass that reported the position.
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) } else { await Task.yield() }
            guard let self else { return }
            self.scheduled = false
            guard !self.dragging else { return }
            self.last = Date()
            scroll()
        }
    }
}

private struct BottomPreference: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Settled messages. Compared element-wise (cheap: unchanged strings share storage), so a
/// stream flush that only touches the live message skips this ForEach entirely. Not wrapped in
/// `.equatable()` so the lazy stack still sees one row per message.
private struct MessageHistory: View, Equatable {
    let messages: [ChatMessage]
    let agent: String
    let profileName: String
    let model: AppModel

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.agent == rhs.agent && lhs.profileName == rhs.profileName && lhs.messages == rhs.messages
    }

    var body: some View {
        ForEach(messages) { message in
            MessageView(message: message, agent: agent, profileName: profileName, model: model)
                .equatable().id(message.id)
        }
    }
}

private struct ActivityRow: View, Equatable {
    let title: String
    let sending: Bool
    let connected: Bool
    let waitingFrom: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.sending == rhs.sending && lhs.connected == rhs.connected && lhs.waitingFrom == rhs.waitingFrom
    }

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "sparkle")
                .foregroundStyle(AppTheme.accent)
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
                .accessibilityHidden(true)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(sending ? "Sending to Hermes…"
                     : connected && waitingFrom.map { context.date >= $0 } == true
                     ? "Waiting for the model’s answer…" : title)
                    .lineLimit(2)
            }
        }.font(.caption).foregroundStyle(.secondary).padding(.leading, 2)
    }
}

private struct ToolActivityView: View, Equatable {
    let steps: [Transcript.ToolStep]
    let expanded: Bool
    let toggle: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.expanded == rhs.expanded && lhs.steps == rhs.steps }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { toggle() } label: {
                HStack(spacing: 7) {
                    Image(systemName: "wrench.and.screwdriver")
                    Text("\(steps.count) tool\(steps.count == 1 ? "" : "s") used")
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                }.font(.caption).foregroundStyle(.secondary).frame(minHeight: 44)
            }.buttonStyle(.plain).accessibilityLabel("Tool activity")
                .accessibilityValue(expanded ? "Expanded" : "Collapsed").accessibilityIdentifier("tool-activity")
            if expanded {
                ForEach(steps) { step in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Image(systemName: step.state == .completed ? "checkmark" : step.state == .stopped ? "minus" : "ellipsis")
                            .foregroundStyle(step.state == .running ? AppTheme.accent : .secondary)
                        Text(step.title)
                        Spacer(minLength: 8)
                        Text(step.state == .completed ? "Completed" : step.state == .stopped ? "Stopped" : "In progress")
                            .foregroundStyle(.secondary)
                    }.font(.caption).padding(.vertical, 5)
                }
            }
        }
    }
}

private struct EmptyChatView: View {
    let model: AppModel
    let suggest: (String) -> Void
    @State private var opening = false

    private var greeting: String {
        switch Calendar.current.component(.hour, from: .now) {
        case 5..<12: "Good morning"
        case 12..<18: "Good afternoon"
        default: "Good evening"
        }
    }

    var body: some View {
        let recent = model.sessions.filter { $0.profile == model.profile && $0.id != model.selected?.storedID }
            .sorted { $0.updated > $1.updated }.prefix(2)
        let blocked = opening || model.sending || model.voiceActive
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                let name = Bundle.main.object(forInfoDictionaryKey: "WorkspaceName") as? String ?? ""
                WorkspaceBanner(title: name.isEmpty ? greeting : greeting + ",\n" + name, subtitle: "How can I help today?")
                if !model.demo {
                    NowSection(model: model, open: { row in open(row.conversation) }, blocked: blocked).padding(.top, 24)
                }
                section("Start a chat with \(model.agent?.title ?? "Hermes")")
                idea("Plan my day", "sun.max", "Help me plan my day around my calendar and priorities.")
                idea("Catch up on email", "envelope", "Summarize my unread email and flag anything that needs a reply.")
                idea("Find time for a meeting", "calendar", "Find open times on my calendar for a meeting this week.")
                if !recent.isEmpty {
                    section("Recent with \(model.agent?.title ?? "Hermes")")
                    ForEach(recent) { chat in
                        Button { open(chat) } label: {
                            HStack {
                                if model.isUnread(chat) { Circle().fill(AppTheme.accent).frame(width: 7, height: 7) }
                                Text(chat.title).lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }.frame(minHeight: 48).contentShape(Rectangle())
                        }.disabled(blocked)
                        Divider()
                    }
                }
            }.font(.subheadline.weight(.medium)).buttonStyle(.plain)
                .padding(.horizontal, 22).padding(.vertical, 16).frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
        }.scrollDismissesKeyboard(.interactively).scrollBounceBehavior(.basedOnSize)
    }

    private func open(_ chat: Conversation) {
        guard !opening else { return }
        opening = true
        Task { await model.open(chat); opening = false }
    }

    private func section(_ title: String) -> some View {
        Text(title.uppercased()).font(.system(.caption2, design: .monospaced, weight: .semibold))
            .tracking(1.4).foregroundStyle(.secondary).padding(.top, 24).padding(.bottom, 5).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func idea(_ title: String, _ icon: String, _ prompt: String) -> some View {
        Button {
            Haptics.select()
            suggest(model.draft.isEmpty ? prompt : model.draft + "\n" + prompt)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.body).foregroundStyle(AppTheme.accent).frame(width: 22)
                Text(title)
                Spacer()
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
            }.frame(minHeight: 48).contentShape(Rectangle())
        }
        Divider()
    }
}

struct MessageView: View, Equatable {
    let message: ChatMessage
    let agent: String
    let profileName: String
    /// Only the chat passes it: retry, edit and discard need the open conversation.
    var model: AppModel?
    private var user: Bool { message.role == "user" }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.message == rhs.message && lhs.agent == rhs.agent && lhs.profileName == rhs.profileName
    }

    var body: some View {
        if message.isNotice { ConversationNote() } else {
            VStack(alignment: .leading, spacing: 8) {
                bubble
                if let model, message.delivery != .confirmed { MessageDelivery(message: message, model: model) }
            }
        }
    }

    private var bubble: some View {
        HStack(alignment: .top) {
            if user { Spacer(minLength: 42) }
            VStack(alignment: user ? .trailing : .leading, spacing: user ? 6 : 10) {
                if !user {
                    HStack(spacing: 8) { AgentAvatar(name: profileName, size: 21); Text(agent).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                }
                Group {
                    if user { Text(verbatim: message.text).lineSpacing(4).foregroundStyle(.white) }
                    else { MarkdownText(text: message.text, cacheKey: message.id.isEmpty ? nil : message.id) }
                }
                    .textSelection(.enabled)
                    .padding(user ? 17 : 0)
                    .background(user ? AppTheme.blue : .clear, in: RoundedRectangle(cornerRadius: 21))
                    .overlay(RoundedRectangle(cornerRadius: 21).strokeBorder(user ? AppTheme.line : .clear))
                if message.intent == .steer, message.delivery == .confirmed {
                    Label("Steer", systemImage: "arrow.turn.up.right").font(.caption).foregroundStyle(.secondary)
                }
                if message.interrupted {
                    Label("Cut off here when Hermes restarted", systemImage: "scissors").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !user { Spacer(minLength: 5) }
        }
        .appContextMenu {
            AppMenuButton("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.text }
            ShareLink(item: message.text) {
                AppMenuLabel(title: "Share", systemImage: "square.and.arrow.up").padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            }.buttonStyle(.plain)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(user ? "user-message" : "assistant-message")
    }
}
