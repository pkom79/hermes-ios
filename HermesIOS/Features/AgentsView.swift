import SwiftUI

/// A search field at the bottom of a sheet, within thumb reach, on an opaque bar.
struct BottomSearchBar<Trailing: View>: View {
    @Binding var text: String
    let prompt: String
    let id: String
    @ViewBuilder let trailing: () -> Trailing
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(prompt, text: $text).focused($focused).submitLabel(.search)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit { focused = false }.accessibilityLabel(prompt).accessibilityIdentifier(id)
                if !text.isEmpty {
                    Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 36, height: 44) }
                        .accessibilityLabel("Clear search")
                }
            }.font(.subheadline).padding(.leading, 14).padding(.trailing, text.isEmpty ? 14 : 4).frame(minHeight: 50)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(AppTheme.line))
            trailing()
        }.buttonStyle(.plain).padding(.horizontal, 18).padding(.vertical, 12).frame(maxWidth: 720).frame(maxWidth: .infinity)
            .barBackground().overlay(alignment: .top) { Divider() }
    }
}

/// The agent switcher: agents that need an answer first, one tap to open any of them, also from their saved copy.
struct QuickProfilePicker: View {
    let model: AppModel
    @State private var managing = false
    @State private var search = ""
    @AppStorage("hermes.showHiddenAgents") private var showHidden = false
    @Environment(\.returnToChat) private var returnToChat
    @Environment(\.dismiss) private var dismiss

    private struct Group: Identifiable { let id: String; let agents: [AgentProfile] }

    private var groups: [Group] {
        let all = showHidden ? model.profiles : model.visibleBots
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty else {
            return [Group(id: "Results", agents: all.filter { "\($0.title) \($0.name) \($0.detail)".localizedStandardContains(query) })]
        }
        let waiting = all.filter { model.board.state($0.name) == .needsYou }
        let rest = all.filter { agent in !waiting.contains { $0.name == agent.name } }
        let pinned = rest.filter { $0.pinned == true }
        let visited = Dictionary(rest.compactMap { agent in model.lastVisited(profile: agent.name).map { (agent.name, $0) } }, uniquingKeysWith: { a, _ in a })
        let recent = rest.filter { $0.pinned != true && visited[$0.name] != nil }.sorted { visited[$0.name]! > visited[$1.name]! }
        let others = rest.filter { $0.pinned != true && visited[$0.name] == nil }
        return [Group(id: "Needs you", agents: waiting), Group(id: "Pinned", agents: pinned), Group(id: "Recent", agents: recent),
                Group(id: waiting.isEmpty && pinned.isEmpty && recent.isEmpty ? "All agents" : "Other agents", agents: others)].filter { !$0.agents.isEmpty }
    }

    var body: some View {
        let groups = groups
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if !model.demo, model.status != .connected {
                        VStack(alignment: .leading, spacing: 4) {
                            ConnectionIndicator(model: model)
                            if case .problem = model.status {
                                Text("Chats open from the copy saved on this iPhone.").font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.horizontal, 14).accessibilityIdentifier("picker-offline")
                    }
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.id).font(.caption.weight(.semibold)).foregroundStyle(group.id == "Needs you" ? AppTheme.accent : .secondary)
                                .padding(.horizontal, 14).accessibilityAddTraits(.isHeader)
                            ForEach(group.agents) { agent in
                                Button { pick(agent) } label: {
                                    AgentPickerRow(agent: agent, state: model.board.state(agent.name), current: agent.name == model.profile,
                                                   unread: model.hasUnread(profile: agent.name), opening: model.openingProfile == agent.name).equatable()
                                }.buttonStyle(.plain).disabled(model.voiceActive).accessibilityIdentifier("quick-profile-\(agent.name)")
                            }
                        }
                    }
                    if model.profiles.isEmpty && !model.demo { SkeletonRows(count: 5) }
                    else if groups.isEmpty || groups[0].agents.isEmpty { ContentUnavailableView.search(text: search) }
                }.padding(.horizontal, 18).padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await model.refreshBoard(everything: true); await model.reloadAvatars() }
            .background(AppTheme.background)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                BottomSearchBar(text: $search, prompt: "Find an agent", id: "agent-search") {
                    Button { managing = true } label: {
                        Image(systemName: "slider.horizontal.3").font(.system(size: 18, weight: .medium)).foregroundStyle(AppTheme.accent)
                            .frame(width: 50, height: 50).background(AppTheme.surface, in: Circle()).overlay(Circle().strokeBorder(AppTheme.line))
                    }.accessibilityLabel("Manage agents").accessibilityIdentifier("manage-agents")
                }
            }
            .navigationTitle("Agents").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                AppToolbarItem(placement: .topBarTrailing) {
                    AppCloseButton(label: "Back to chat") { close() }.accessibilityIdentifier("return-to-chat")
                }
            }
            .navigationDestination(isPresented: $managing) { AgentsHubView(app: model) }
        }.presentationBackground(AppTheme.background).presentationDetents([.large])
    }

    private func close() { if let returnToChat { returnToChat() } else { dismiss() } }

    private func pick(_ agent: AgentProfile) {
        Haptics.select(); close()
        // The chat that waits for an answer, even when it is not the agent's main one.
        if let row = model.boardRows.first(where: { $0.profile == agent.name && $0.state == .needsYou }) { Task { await model.open(row.conversation) } }
        else if agent.name != model.profile || model.selected == nil { Task { await model.openBot(agent) } }
    }
}

private struct AgentPickerRow: View, Equatable {
    let agent: AgentProfile
    let state: AgentBoard.State?
    let current: Bool
    let unread: Bool
    let opening: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.agent == b.agent && a.state == b.state && a.current == b.current && a.unread == b.unread && a.opening == b.opening
    }

    private var status: String? {
        switch state { case .needsYou: "Needs you"; case .working: "Working"; default: unread ? "New reply" : nil }
    }

    var body: some View {
        HStack(spacing: 13) {
            AgentAvatar(name: agent.name, size: 38)
            VStack(alignment: .leading, spacing: 3) {
                Text(agent.title).font(.subheadline.weight(unread || state == .needsYou ? .semibold : .medium)).foregroundStyle(.primary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                if let status { Text(status).font(.caption.weight(.semibold)).foregroundStyle(AppTheme.accent) }
                else {
                    let detail = agent.preview.isEmpty ? agent.detail : agent.preview
                    if !detail.isEmpty {
                        Text(detail.replacingOccurrences(of: "\n", with: " ")).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if opening { ProgressView().controlSize(.small) }
            else if state == .needsYou { Image(systemName: "hand.raised.fill").foregroundStyle(AppTheme.accent).accessibilityHidden(true) }
            else if state == .working {
                Image(systemName: "ellipsis").foregroundStyle(AppTheme.accent).symbolEffect(.pulse, options: .repeating).accessibilityHidden(true)
            } else if unread { Circle().fill(AppTheme.accent).frame(width: 8, height: 8).accessibilityHidden(true) }
            if current { Image(systemName: "checkmark.circle.fill").foregroundStyle(AppTheme.accent).accessibilityLabel("Open now") }
        }.padding(.horizontal, 14).padding(.vertical, 10).frame(minHeight: 58)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(state == .needsYou || current ? AppTheme.accent.opacity(0.35) : AppTheme.line))
            .contentShape(RoundedRectangle(cornerRadius: 18))
            .accessibilityElement(children: .combine).accessibilityAddTraits(current ? .isSelected : [])
    }
}

private enum ConversationFilter: String, CaseIterable {
    case conversations, unread, archived
    var title: String {
        switch self {
        case .conversations: "All"
        case .unread: "Unread"
        case .archived: "Archived"
        }
    }
}

struct SessionsView: View {
    let model: AppModel
    @State private var search = ""
    @State private var remoteRows: [Conversation]?
    @State private var total = 0
    @State private var resultScope = ""
    @State private var filter: ConversationFilter = .conversations
    @State private var renaming: Conversation?
    @State private var renamedTitle = ""
    @State private var loading = false
    @State private var loadError: String?
    @State private var openingID: String?
    @State private var refreshID = UUID()
    /// Matches in the other agents' chats, filled in as each agent answers.
    @State private var elsewhere: [Conversation] = []
    @State private var searchingElsewhere = false
    @State private var unreachable: [String] = []
    @Environment(\.dismiss) private var dismiss
    @Environment(\.returnToChat) private var returnToChat
    @Environment(\.dynamicTypeSize) private var typeSize

    private var archived: Bool { filter == .archived }
    private var queryScope: String { "\(model.attachmentContext)|\(search)|\(archived)" }
    private var loadedRows: [Conversation] {
        (resultScope == queryScope ? (remoteRows ?? []) : (archived ? [] : model.sessions)).filter { $0.profile == model.profile }
    }
    private var conversations: [Conversation] {
        var rows = loadedRows
        // The native roster exposes the hidden Bot Chat omitted from ordinary history.
        if !archived, search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let botChat = model.botConversations[model.profile], !rows.contains(where: { $0.id == botChat.id }) {
            rows.append(botChat)
        }
        return rows.sorted { $0.updated > $1.updated }
    }
    private var filtered: [Conversation] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let searched = resultScope == queryScope && remoteRows != nil && !query.isEmpty ? conversations
            : conversations.filter { query.isEmpty || "\($0.title) \($0.preview)".localizedStandardContains(query) }
        return filter == .unread ? searched.filter { model.isUnread($0) } : searched
    }
    private var sections: [(title: String, rows: [Conversation])] {
        let calendar = Calendar.current
        let week = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: Date())) ?? Date()
        let grouped = Dictionary(grouping: filtered) { item -> Int in
            if calendar.isDateInToday(item.updated) { return 0 }
            if calendar.isDateInYesterday(item.updated) { return 1 }
            return item.updated >= week ? 2 : 3
        }
        return ["Today", "Yesterday", "Last 7 days", "Earlier"].enumerated().compactMap { index, title in
            guard let rows = grouped[index], !rows.isEmpty else { return nil }
            return (title, rows)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.agent?.title ?? "Hermes").font(.title2.weight(.semibold)).tracking(-0.4)
                        Text(searchText.isEmpty ? "\(conversations.count) chat\(conversations.count == 1 ? "" : "s")" : "Searching all agents")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    AgentAvatar(name: model.profile, size: 42)
                }.padding(.top, 12).padding(.bottom, 2)
                AppSegmented(title: "History", selection: $filter, options: ConversationFilter.allCases.map { (value: $0, label: $0.title) }, identifier: "history-filter")
                if !model.demo && model.state != .connected {
                    ConnectionIndicator(model: model)
                }
                if let loadError, model.state == .connected {
                    HStack(spacing: 12) {
                        Text(loadError).font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("Try again") { Task { await refresh() } }.font(.caption.weight(.medium)).disabled(loading)
                    }.padding(14).background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 20))
                }
                if (loading || (!model.demo && model.state == .connecting)) && conversations.isEmpty {
                    VStack(spacing: 8) { SkeletonRows(count: 5, avatar: false, card: true) }
                } else if conversations.isEmpty {
                    if searchText.isEmpty {
                        ContentUnavailableView(archived ? "No archived chats" : "No chats yet",
                            systemImage: archived ? "archivebox" : "bubble.left.and.bubble.right",
                            description: Text(archived ? "Touch and hold a chat to archive it." : "Your chats with \(model.agent?.title ?? "this agent") appear here."))
                    }
                } else if filtered.isEmpty && filter == .unread && search.isEmpty {
                    ContentUnavailableView("You’re up to date", systemImage: "checkmark.bubble",
                        description: Text("Chats with new replies appear here."))
                } else if !filtered.isEmpty {
                    ForEach(sections, id: \.title) { section in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(section.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 4)
                            LazyVStack(spacing: 8) {
                                ForEach(section.rows) { session in conversationRow(session) }
                            }
                        }
                    }
                }
                if !searchText.isEmpty { otherAgents }
                if !model.demo, resultScope == queryScope, search.isEmpty, loadedRows.count < total {
                    Button(loading ? "Loading…" : "Older chats") { Task { await loadPage(more: true) } }.disabled(loading).frame(minHeight: 44)
                }
            }.padding(.horizontal, 22).padding(.bottom, 24).frame(maxWidth: 680).frame(maxWidth: .infinity)
        }.scrollDismissesKeyboard(.interactively)
            .background(AppTheme.background)
            .navigationTitle("History").navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) { controls }
            .appNavigationBar()
            .toolbar {
                AppToolbarItem(placement: .topBarTrailing) {
                    AppCloseButton(label: "Close history") { close() }
                        .accessibilityIdentifier("return-to-chat")
                }
            }
            .task(id: "\(model.activeConnection?.id.uuidString ?? "demo")|\(model.profile)|\(model.state == .connected)") {
                refreshID = UUID(); loading = false; loadError = nil
                if model.demo || model.state == .connected { await refresh() }
            }
            .task(id: "\(search)|\(archived)") {
                do { try await Task.sleep(for: .milliseconds(300)); try Task.checkCancellation() } catch { return }
                async let others: Void = loadElsewhere()
                await loadPage(more: false)
                await others
            }
            .appAlert("Rename chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Title", text: $renamedTitle)
                Button("Save") {
                    guard let row = renaming else { return }; renaming = nil
                    Task { do { try await model.updateConversation(row, patch: ["title": .string(renamedTitle)]); await loadPage(more: false) } catch { loadError = error.localizedDescription } }
                }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
    }

    private func close() { if let returnToChat { returnToChat() } else { dismiss() } }

    private var searchText: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    @ViewBuilder private var otherAgents: some View {
        let rows = filter == .unread ? elsewhere.filter { model.isUnread($0) } : elsewhere
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Other agents").font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                if searchingElsewhere { ProgressView().controlSize(.mini) }
            }.padding(.horizontal, 4)
            LazyVStack(spacing: 8) { ForEach(rows, id: \.everywhereID) { session in conversationRow(session) } }
            if rows.isEmpty, !searchingElsewhere {
                Text(model.state == .connected ? "No matches in other agents." : "Connect to search other agents.").font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 4)
            }
            if !unreachable.isEmpty {
                Text("Couldn’t search \(unreachable.sorted().formatted(.list(type: .and))).").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
            }
        }.accessibilityElement(children: .contain).accessibilityIdentifier("search-other-agents")
        if filtered.isEmpty, rows.isEmpty, !searchingElsewhere, !loading { ContentUnavailableView.search(text: search) }
    }

    private func loadElsewhere() async {
        let query = searchText
        elsewhere = []; unreachable = []; searchingElsewhere = false
        guard !query.isEmpty, !model.demo, model.state == .connected else { return }
        searchingElsewhere = true
        await model.searchOtherAgents(query, archived: archived) { agent, rows in
            guard query == searchText else { return }
            if let rows { elsewhere = (elsewhere + rows).sorted { $0.updated > $1.updated } } else { unreachable.append(agent.title) }
        }
        if query == searchText { searchingElsewhere = false }
    }

    private func conversationRow(_ session: Conversation) -> some View {
        let current = model.selected?.storedID == session.id && model.selected?.profile == session.profile
        let unread = model.isUnread(session)
        let status = model.conversationStatus(session)
        let isBotChat = model.botConversations[session.profile]?.id == session.id
        let elsewhere = session.profile != model.profile
        return Button {
            guard openingID == nil else { return }
            if current && (model.demo || model.state != .connected || model.selected?.runtimeID.isEmpty == false) {
                close(); return
            }
            openingID = session.id
            Task {
                await model.open(session)
                openingID = nil
                if model.selected?.profile == session.profile, isBotChat || model.selected?.storedID == session.id,
                   model.demo || model.state != .connected || model.selected?.runtimeID.isEmpty == false { close() }
            }
        } label: {
            HStack(spacing: 12) {
                if elsewhere { AgentAvatar(name: session.profile, size: 32) }
                else {
                    Image(systemName: unread ? "bubble.left.fill" : current ? "bubble.left.and.bubble.right.fill" : "bubble.left")
                        .font(.system(size: 15)).foregroundStyle(current || unread ? AppTheme.accent : .secondary)
                        .frame(width: 32, height: 32)
                        .background(current ? AppTheme.accent.opacity(0.08) : AppTheme.background, in: RoundedRectangle(cornerRadius: 11))
                }
                VStack(alignment: .leading, spacing: 5) {
                    if elsewhere {
                        Text(model.profiles.first { $0.name == session.profile }?.title ?? session.profile).font(.caption.weight(.semibold)).foregroundStyle(AppTheme.accent)
                    }
                    Text(isBotChat || session.title == "Bot Chat" ? "Main chat" : session.title).font(.system(.subheadline, design: .default, weight: unread ? .semibold : .medium))
                        .foregroundStyle(.primary).lineLimit(typeSize.isAccessibilitySize ? nil : 1).truncationMode(.tail)
                    if !session.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(session.preview.replacingOccurrences(of: "\n", with: " "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? 2 : 1).truncationMode(.tail)
                    }
                    if let status {
                        Text(status).font(.caption2.weight(.medium)).foregroundStyle(AppTheme.accent)
                    }
                    if typeSize.isAccessibilitySize { conversationDate(session) }
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 7) {
                    if !typeSize.isAccessibilitySize { conversationDate(session).fixedSize() }
                    if openingID == session.id { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium)).foregroundStyle(.tertiary) }
                }
            }.padding(.horizontal, 14).padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
                .background(current ? AppTheme.accent.opacity(0.055) : AppTheme.surface, in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(current ? AppTheme.accent.opacity(0.2) : AppTheme.line.opacity(0.6)))
                .contentShape(RoundedRectangle(cornerRadius: 20))
        }.buttonStyle(.plain).disabled(openingID != nil || model.sending || model.voiceActive)
            .appContextMenu {
                // The native canonical title is an identity; edit the bot's display name in Agents.
                if !isBotChat && !elsewhere {
                AppMenuButton("Rename", systemImage: "pencil") { renamedTitle = session.title; renaming = session }
                AppMenuButton(archived ? "Restore" : "Archive", systemImage: archived ? "tray.and.arrow.up" : "archivebox") {
                    Task { do { try await model.updateConversation(session, patch: ["archived": .bool(!archived)]); await loadPage(more: false) } catch { loadError = error.localizedDescription } }
                }.disabled(current && model.transcript.running)
                }
            }
            .accessibilityIdentifier("conversation-" + session.id)
            .accessibilityAddTraits(current ? .isSelected : [])
    }

    private func conversationDate(_ session: Conversation) -> some View {
        Text(session.updated, format: Calendar.current.isDateInToday(session.updated) ? .dateTime.hour().minute() : .dateTime.day().month(.abbreviated))
            .font(.caption2).foregroundStyle(.secondary)
    }

    private var controls: some View {
        BottomSearchBar(text: $search, prompt: "Search all chats", id: "history-search") {
            Button { model.newChat(); close() } label: {
                Image(systemName: "square.and.pencil").font(.system(size: 20, weight: .medium))
                    .frame(width: 50, height: 50).foregroundStyle(.white).background(AppTheme.blue, in: Circle())
            }.disabled(model.sending || model.voiceActive).accessibilityLabel("New chat")
        }
    }

    private func refresh() async {
        guard !loading, model.demo || model.state == .connected else { return }
        let attempt = UUID(); refreshID = attempt
        let revision = model.historyRevision
        loading = true; loadError = nil
        defer { if refreshID == attempt { loading = false } }
        do { try await model.refreshSessions(); loading = false; await loadPage(more: false) }
        catch is CancellationError { }
        catch {
            guard refreshID == attempt, model.state == .connected, revision == model.historyRevision else { return }
            let reason = String(error.localizedDescription.prefix(240))
            if let rpc = error as? RPCFailure, rpc.code > 0 || rpc.code == -32601 {
                loadError = "\(reason) (Hermes \(rpc.code))"
            } else { loadError = reason }
        }
    }
    private func loadPage(more: Bool) async {
        guard !model.demo, model.state == .connected else { return }
        let attempt = UUID(); refreshID = attempt
        let scope = model.attachmentContext, query = search, isArchive = archived
        let previous = more ? (remoteRows ?? []) : []
        loading = true; loadError = nil
        defer { if refreshID == attempt { loading = false } }
        do {
            let page = try await model.historyPage(query: query, offset: previous.count, archived: isArchive)
            try Task.checkCancellation()
            guard refreshID == attempt, scope == model.attachmentContext, query == search, isArchive == archived else { return }
            let rows = query.isEmpty ? page["sessions"].array : page["results"].array.filter { $0["archived"].bool == isArchive }
            var known = Set(previous.map(\.id))
            remoteRows = previous + rows.map { Conversation($0, profile: model.profile) }.filter { known.insert($0.id).inserted }
            resultScope = queryScope
            total = query.isEmpty ? page["total"].int : rows.count
        } catch is CancellationError { }
        catch { if refreshID == attempt { loadError = error.localizedDescription } }
    }
}

private extension Conversation {
    var everywhereID: String { profile + ":" + id }
}
