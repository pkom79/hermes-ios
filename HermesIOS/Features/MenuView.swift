import SwiftUI

/// Everything reachable from the menu, its favorites and its search. Agent settings pages live in `AgentSettingsPage`.
enum AppDestination: String, Identifiable, CaseIterable, Hashable {
    case history, routines, kanban, workspace, groups, skills, agents, connections, notifications, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .history: "History"
        case .routines: "Routines"
        case .kanban: "Kanban"
        case .workspace: "Workspace"
        case .groups: "Groups"
        case .skills: "Skills"
        case .agents: "Manage agents"
        case .connections: "Connections"
        case .notifications: "Notifications"
        case .about: "About"
        }
    }
    var detail: String {
        switch self {
        case .history: "Find an earlier chat"
        case .routines: "Scheduled work"
        case .kanban: "Task board"
        case .workspace: "Projects and files"
        case .groups: "Chats with several agents"
        case .skills: "What this agent knows how to do"
        case .agents: "Create, rename, hide or delete"
        case .connections: "Your Hermes servers"
        case .notifications: "Replies, approvals and routines"
        case .about: "Version and source code"
        }
    }
    /// Other words people search with. Never shown.
    var keywords: String {
        switch self {
        case .history: "conversations sessions search past"
        case .routines: "cron jobs automations schedule tasks"
        case .kanban: "tasks cards to do"
        case .workspace: "documents repositories git"
        case .groups: "team rooms together"
        case .skills: "abilities plugins"
        case .agents: "bots profiles"
        case .connections: "gateway login address"
        case .notifications: "alerts push previews"
        case .about: "licenses"
        }
    }
    var symbol: String {
        switch self {
        case .history: "bubble.left.and.bubble.right"
        case .routines: "clock.arrow.2.circlepath"
        case .kanban: "rectangle.split.3x1"
        case .workspace: "folder"
        case .groups: "person.2"
        case .skills: "sparkles"
        case .agents: "person.crop.circle.badge.plus"
        case .connections: "server.rack"
        case .notifications: "bell.badge"
        case .about: "info.circle"
        }
    }
    static let work: [AppDestination] = [.history, .routines, .kanban, .workspace, .groups]
    static let settings: [AppDestination] = [.notifications, .about]
}

enum MenuRoute: Hashable {
    case destination(AppDestination)
    case agent(String)
    case agentPage(String, AgentSettingsPage)
    case favorites
}

/// The single menu over the chat: one navigation stack, native lists and pushes.
struct MenuView: View {
    let model: AppModel
    @State private var path: [MenuRoute] = []
    @AppStorage(OpeningScreen.preference) private var openingScreen = OpeningScreen.lastChat
    @State private var search = ""
    @State private var store: AgentConfigStore?
    @State private var switching: SavedConnection?
    @AppStorage("hermes.favoriteTools") private var savedFavorites = "routines,workspace,history"
    @AppStorage("hermes.showHiddenAgents") private var showHidden = false
    @Environment(\.returnToChat) private var returnToChat
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var favorites: [AppDestination] { FavoriteTools.decode(savedFavorites) }
    private var agents: [AgentProfile] {
        showHidden ? model.profiles.sorted { ($0.pinned == true ? 0 : 1) < ($1.pinned == true ? 0 : 1) } : model.visibleBots
    }
    private var hasHiddenAgents: Bool { model.profiles.contains { $0.hidden == true && $0.name != model.profile } }
    private var otherServers: [SavedConnection] { model.connections.filter { $0.id != model.activeConnection?.id } }
    private var canSwitch: Bool { !model.voiceActive }

    var body: some View {
        NavigationStack(path: $path) {
            AppList {
                AppSearchSection(text: $search, prompt: "Tools, agents, settings")
                if query.isEmpty { home } else { results }
            }.modernList()
                .navigationTitle("Tools").navigationBarTitleDisplayMode(.large)
                .toolbar {
                    AppToolbarItem(placement: .topBarTrailing) {
                        AppCloseButton(label: "Back to chat") { close() }
                            .accessibilityIdentifier("return-to-chat")
                    }
                }
                .navigationDestination(for: MenuRoute.self) { destination($0) }
                .task(id: query.isEmpty) {
                    // Settings fields are searched in the current agent's configuration, loaded once on first search.
                    guard !query.isEmpty, store == nil else { return }
                    let loaded = AgentConfigStore(app: model, profile: model.profile)
                    store = loaded
                    await loaded.load()
                }
                .appConfirm("Switch to \(switching?.name ?? "")?", isPresented: Binding(get: { switching != nil }, set: { if !$0 { switching = nil } })) {
                    Button("Switch") {
                        guard let connection = switching else { return }; switching = nil
                        Task { await model.activate(connection) }
                    }
                } message: { Text("You’ll see that server’s agents. This chat stays on the current server.") }
        }.presentationBackground(AppTheme.background)
    }

    // MARK: Home

    @ViewBuilder private var home: some View {
        Section {
            NavigationLink(value: MenuRoute.agent(model.profile)) { currentAgent }
                .accessibilityIdentifier("menu-current-agent")
        }.listSectionSeparator(.hidden, edges: .top)
        Section {
            if favorites.isEmpty {
                Text("Pin up to three shortcuts.").font(.caption).foregroundStyle(.secondary)
            } else {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    ForEach(favorites) { entry in
                        Button { path.append(.destination(entry)) } label: {
                            VStack(spacing: 9) {
                                Image(systemName: entry.symbol).font(.system(size: 20)).foregroundStyle(AppTheme.accent)
                                Text(entry.title).font(.caption.weight(.medium)).foregroundStyle(.primary)
                                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2).multilineTextAlignment(.center)
                            }.frame(maxWidth: .infinity, minHeight: 75).padding(.horizontal, 5).padding(.vertical, 8)
                                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 20))
                                .contentShape(RoundedRectangle(cornerRadius: 20))
                        }.buttonStyle(.plain).accessibilityIdentifier("favorite-tool-\(entry.rawValue)")
                    }
                }.listRowBackground(Color.clear).listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 8, trailing: 0))
            }
        } header: {
            HStack {
                Text("Quick access")
                Spacer()
                Button(favorites.isEmpty ? "Add" : "Edit") { path.append(.favorites) }
                    .font(.caption.weight(.medium)).foregroundStyle(AppTheme.accent).frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("Edit quick access").accessibilityIdentifier("edit-tool-favorites")
            }
        }
        Section("Work") {
            ForEach(AppDestination.work) { destinationRow($0) }
        }
        Section("Connections") {
            NavigationLink(value: MenuRoute.destination(.connections)) {
                MenuLabel(title: model.activeConnection?.name ?? (model.demo ? "Demo" : "Hermes"),
                          detail: model.demo ? "Sample chats, no server" : model.status.label, symbol: AppDestination.connections.symbol,
                          tint: model.demo || model.status == .connected ? AppTheme.accent : .orange)
            }.accessibilityIdentifier("space-connections")
            if model.state == .signInRequired, !model.demo {
                Button("Sign in again") { model.signInRequest = model.activeConnection }.foregroundStyle(AppTheme.accent)
            }
            ForEach(otherServers) { connection in
                Button { switching = connection } label: {
                    MenuLabel(title: connection.name, detail: "Switch to \(connection.endpoint.baseURL.host ?? "this server")", symbol: "arrow.left.arrow.right")
                }.buttonStyle(.plain).disabled(model.sending || model.voiceActive)
            }
        }
        Section {
            ForEach(agents) { agentRow($0) }
            if agents.isEmpty && !model.demo && model.state != .offline { SkeletonRows(count: 3) }
            if hasHiddenAgents || showHidden {
                Toggle("Show hidden agents", isOn: $showHidden).font(.subheadline)
                    .accessibilityIdentifier("menu-show-hidden")
            }
            destinationRow(.agents)
        } header: { Text("Agents") } footer: {
            Text("Tap an agent to chat, or \(Image(systemName: "slider.horizontal.3")) for its settings.").font(.footnote)
        }
        Section("App") {
            Picker(selection: $openingScreen) {
                ForEach(OpeningScreen.allCases, id: \.self) { screen in
                    Text(screen.title).tag(screen)
                }
            } label: {
                Label("Opening screen", systemImage: "rectangle.portrait.on.rectangle.portrait")
            }
            .pickerStyle(.menu)
            .accessibilityHint("Applies the next time Hermes PK starts.")
            .accessibilityIdentifier("opening-screen")
            ForEach(AppDestination.settings) { destinationRow($0) }
        }
    }

    private var currentAgent: some View {
        HStack(spacing: 14) {
            AgentAvatar(name: model.profile, size: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(model.agent?.title ?? "Hermes").font(.system(.title3, design: .default)).foregroundStyle(.primary)
                let detail = model.agent?.model ?? ""
                Text(detail.isEmpty ? "Settings" : detail).font(.caption).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            }
        }.padding(.vertical, 8).accessibilityElement(children: .combine)
            .accessibilityHint("Opens this agent’s settings")
    }

    private func destinationRow(_ entry: AppDestination) -> some View {
        NavigationLink(value: MenuRoute.destination(entry)) {
            MenuLabel(title: entry.title, detail: entry.detail, symbol: entry.symbol)
        }.accessibilityIdentifier("space-\(entry.rawValue)")
    }

    private func agentRow(_ agent: AgentProfile) -> some View {
        let current = agent.name == model.profile
        let unread = model.hasUnread(profile: agent.name)
        let state = model.board.state(agent.name)
        let detail = state == .needsYou ? "Needs you" : state == .working ? "Working" : agent.name == "default" && agent.detail.isEmpty ? "Main agent" : agent.detail
        return HStack(spacing: 4) {
            Button { open(agent) } label: {
                HStack(spacing: 13) {
                    AgentAvatar(name: agent.name, size: 38)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(agent.title).font(.subheadline.weight(unread ? .semibold : .medium)).foregroundStyle(.primary)
                            if agent.hidden == true { Image(systemName: "eye.slash").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Hidden") }
                        }
                        if !detail.isEmpty {
                            Text(detail.replacingOccurrences(of: "\n", with: " ")).font(.caption.weight(state == nil ? .regular : .semibold))
                                .foregroundStyle(state == nil ? .secondary : AppTheme.accent).lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if unread { Circle().fill(AppTheme.accent).frame(width: 7, height: 7).accessibilityHidden(true) }
                    if current { Image(systemName: "checkmark.circle.fill").foregroundStyle(AppTheme.accent).accessibilityHidden(true) }
                }.padding(.vertical, 4).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!canSwitch && !current)
                .accessibilityIdentifier("menu-agent-\(agent.name)")
                .accessibilityValue(unread ? "Unread chat" : current ? "Selected agent" : "")
            Button { path.append(.agent(agent.name)) } label: {
                Image(systemName: "slider.horizontal.3").font(.system(size: 16)).foregroundStyle(.secondary).frame(width: 44, height: 44)
            }.buttonStyle(.borderless).accessibilityLabel("Settings for \(agent.title)")
                .accessibilityIdentifier("menu-agent-settings-\(agent.name)")
        }.swipeActions(edge: .trailing) {
            Button("Settings", systemImage: "slider.horizontal.3") { path.append(.agent(agent.name)) }.tint(AppTheme.accent)
        }
    }

    // MARK: Search

    @ViewBuilder private var results: some View {
        let destinations = AppDestination.allCases.filter { matches("\($0.title) \($0.detail) \($0.keywords)") }
        let pages = AgentSettingsPage.allCases.filter { matches("\($0.title) \($0.detail) \($0.keywords)") }
        let found = model.profiles.filter { (showHidden || $0.hidden != true || $0.name == model.profile) && matches("\($0.title) \($0.name) \($0.detail)") }
        let fields = store.map { store in store.keys.filter { SettingsCatalog.matches(query, key: $0, description: store.description($0)) } } ?? []
        if destinations.isEmpty && pages.isEmpty && found.isEmpty && fields.isEmpty {
            if store?.loading == true { SkeletonRows(count: 3, avatar: false) }
            else { ContentUnavailableView.search(text: query) }
        }
        if !destinations.isEmpty || !pages.isEmpty {
            Section("Go to") {
                ForEach(destinations) { destinationRow($0) }
                ForEach(pages) { page in
                    NavigationLink(value: MenuRoute.agentPage(model.profile, page)) {
                        MenuLabel(title: page.title, detail: "\(model.agent?.title ?? "Hermes") settings", symbol: page.symbol)
                    }.accessibilityIdentifier("space-agent-\(page.rawValue)")
                }
            }
        }
        if !found.isEmpty { Section("Agents") { ForEach(found) { agentRow($0) } } }
        if let store, !fields.isEmpty { SettingsSearchResults(store: store, query: query) }
    }

    private func matches(_ text: String) -> Bool {
        let haystack = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace).allSatisfy { haystack.contains($0) }
    }

    // MARK: Routing

    @ViewBuilder private func destination(_ route: MenuRoute) -> some View {
        switch route {
        case .destination(let entry):
            switch entry {
            case .history: SessionsView(model: model)
            case .routines: RoutinesView(model: model)
            case .kanban: KanbanView(app: model)
            case .workspace: WorkspaceView(app: model)
            case .groups:
                if let connection = model.activeConnection { GroupsView(app: model, connectionID: connection.id) }
                else {
                    ContentUnavailableView("No groups", systemImage: "person.2", description: Text("Connect to Hermes to see your groups."))
                        .background(AppTheme.background).navigationTitle("Groups").navigationBarTitleDisplayMode(.inline)
                }
            case .skills: SkillsView(app: model, profile: model.profile)
            case .agents: AgentsHubView(app: model)
            case .connections: ConnectionsView(model: model)
            case .notifications: NotificationsView(connections: model.connections)
            case .about: AboutView(model: model)
            }
        case .agent(let name): AgentSettingsView(app: model, profile: name)
        case .agentPage(let name, let page): AgentSettingsPageHost(app: model, profile: name, page: page)
        case .favorites: FavoriteToolsEditor(savedFavorites: $savedFavorites)
        }
    }

    private func open(_ agent: AgentProfile) {
        close()
        if agent.name != model.profile { Task { await model.openBot(agent) } }
    }

    private func close() { if let returnToChat { returnToChat() } else { dismiss() } }
}

/// The icon tile, title and detail used by every menu row.
struct MenuLabel: View {
    let title: String
    let detail: String
    let symbol: String
    var tint = AppTheme.accent
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(tint).frame(width: 38, height: 38)
                .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 12)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 3).contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}

private enum FavoriteTools {
    static let available: [AppDestination] = [.history, .routines, .kanban, .workspace, .groups, .skills, .agents, .connections]
    static func decode(_ value: String) -> [AppDestination] {
        var seen = Set<AppDestination>()
        return Array(value.split(separator: ",").compactMap { AppDestination(rawValue: String($0)) }
            .filter { available.contains($0) && seen.insert($0).inserted }.prefix(3))
    }
}

private struct FavoriteToolsEditor: View {
    @Binding var savedFavorites: String
    @Environment(\.dismiss) private var dismiss
    private var favorites: [AppDestination] { FavoriteTools.decode(savedFavorites) }

    var body: some View {
        AppList {
            Section {
                ForEach(FavoriteTools.available) { entry in
                    let selected = favorites.contains(entry)
                    Button {
                        var next = favorites
                        if selected { next.removeAll { $0 == entry } }
                        else if next.count < 3 { next.append(entry) }
                        savedFavorites = next.map(\.rawValue).joined(separator: ",")
                    } label: {
                        HStack(spacing: 13) {
                            Image(systemName: entry.symbol).frame(width: 24).foregroundStyle(AppTheme.accent)
                            Text(entry.title).foregroundStyle(.primary)
                            Spacer(minLength: 0)
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? AppTheme.accent : .secondary)
                        }.frame(minHeight: 44)
                    }.disabled(!selected && favorites.count == 3)
                        .accessibilityValue(selected ? "Added" : "")
                        .accessibilityIdentifier("favorite-option-\(entry.rawValue)")
                }
            } header: { Text("\(favorites.count) of 3") }
            footer: { Text("Choose up to three shortcuts. They stay at the top of Tools, in the order you chose them.").font(.footnote) }
        }.modernList()
            .navigationTitle("Quick access").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                AppToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("close-tool-favorites")
                }
            }
    }
}
