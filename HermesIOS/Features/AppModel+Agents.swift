import Foundation

/// Opening an agent, and knowing what the others are doing.
extension AppModel {
    /// Shows the saved chat at once, then connects it. A newer choice always replaces this one.
    func openBot(_ bot: AgentProfile) async {
        guard !voiceActive else { return }
        if demo { openDemoBot(bot); return }
        let pick = UUID()
        latestPick = pick; openingProfile = bot.name
        defer { if latestPick == pick { openingProfile = nil } }
        // A send is acknowledged within moments. Wait for it instead of ignoring the tap.
        while sending {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            guard latestPick == pick, !voiceActive else { return }
        }
        let known = botConversations[bot.name]?.id ?? bot.canonicalID
        let connection = connectionGeneration
        // The lookup travels with the resume instead of after it. Sending waits for both (`openingProfile`).
        // The registry has the last word, also for a hidden chat. A failed lookup never means there is none.
        let lookup = state == .connected ? socket.map { socket in Task { try await botChat(bot, known: known, on: socket) } } : nil
        defer { lookup?.cancel() }
        do {
            if let known { try await show(Conversation(["id": .string(known), "title": "Bot Chat"], profile: bot.name), title: bot.title) }
            else { showUnstarted(bot) }
            guard latestPick == pick, connection == connectionGeneration, let lookup else { return }
            let selection = selectionGeneration
            let found = try await lookup.value
            guard latestPick == pick, selection == selectionGeneration, connection == connectionGeneration, state == .connected else { return }
            if found.id != selected?.storedID || selected?.runtimeID.isEmpty == true { try await show(found, title: bot.title) }
        } catch {
            guard latestPick == pick, connection == connectionGeneration else { return }
            if state == .connected { selected?.runtimeID = "" }     // unconfirmed: nothing can be sent into the wrong chat
            guard foreground, !(error is CancellationError) else { return }
            notice = error.localizedDescription
        }
    }

    private func showUnstarted(_ bot: AgentProfile) {
        saveCurrent()
        selectionGeneration = UUID(); hydratedSelection = nil
        selected = ChatSnapshot(storedID: "", profile: bot.name, title: bot.title)
        profile = bot.name; chatError = nil; conversationActivity.visit(profile: bot.name)
        transcript = Transcript(); draft = workspaceDrafts[draftKey] ?? ""
    }

    private func botChat(_ bot: AgentProfile, known: String?, on socket: HermesSocket) async throws -> Conversation {
        let lookup: JSONValue = ["profile": .string(bot.name), "title": "Bot Chat", "include_hidden": true]
        if let row = try await socket.call("session.list", lookup)["sessions"].array.first { return Conversation(row, profile: bot.name) }
        guard known == nil else { throw RPCFailure("This agent’s chat is unavailable for the moment. Try again shortly.") }
        guard hasBotProtocol else { throw RPCFailure("Update Hermes to chat with this agent.") }
        let created = try await socket.call("session.create", ["close_on_disconnect": false, "profile": .string(bot.name), "title": "Bot Chat", "hidden": true, "follow_profile_config": true])
        // Current servers name the chat while creating it, and hand back the existing one if another device was first.
        if let row = try await socket.call("session.list", lookup)["sessions"].array.first { return Conversation(row, profile: bot.name) }
        _ = try await socket.call("session.title", ["session_id": created["session_id"], "title": "Bot Chat"], sessionProfile: bot.name)
        return Conversation(["id": created["stored_session_id"], "title": "Bot Chat"], profile: bot.name)
    }

    // MARK: Lists

    /// Asks for previews and last activity where the server offers them.
    func sessionList(_ profile: String, limit: Int, on socket: HermesSocket) async throws -> JSONValue {
        let plain: [String: JSONValue] = ["profile": .string(profile), "limit": .number(Double(limit))]
        guard listsPreviews, socket.sessionAuthority else { return try await socket.call("session.list", .object(plain)) }
        do { return try await socket.call("session.list", .object(plain.merging(["picker": true]) { a, _ in a })) }
        catch let error as RPCFailure where error.rejectsParameters {
            listsPreviews = false
            return try await socket.call("session.list", .object(plain))
        }
    }

    /// Every other visible agent's conversations with these words, reported agent by agent as they arrive.
    /// `nil` rows mean that agent could not be searched.
    func searchOtherAgents(_ query: String, archived: Bool, found: (AgentProfile, [Conversation]?) -> Void) async {
        let connection = activeConnection?.id
        await withTaskGroup(of: (AgentProfile, [Conversation]?).self) { group in
            for agent in visibleBots where agent.name != profile {
                group.addTask { [weak self] in
                    let result = try? await self?.toolRequest("/api/sessions/search", query: [.init(name: "limit", value: "30"), .init(name: "q", value: query)],
                                                              connectionID: connection, profile: agent.name, pinned: true)
                    return (agent, result?["results"].array.filter { $0["archived"].bool == archived }.map { Conversation($0, profile: agent.name) })
                }
            }
            for await (agent, rows) in group { if !Task.isCancelled { found(agent, rows) } }
        }
    }

    /// Opens exactly the chat of a board row or a search result, also an agent's own chat.
    func open(_ conversation: Conversation) async {
        if botConversations[conversation.profile]?.id == conversation.id, let bot = profiles.first(where: { $0.name == conversation.profile }) { await openBot(bot) }
        else { await openConversation(conversation) }
    }

    // MARK: Board

    var boardRows: [AgentBoard.Row] {
        let visible = Set(visibleBots.map(\.name))
        return board.rows(sessions + recent.values.flatMap { $0 } + Array(botConversations.values), visible: visible) { self.isUnread($0) }
    }
    var needsYouCount: Int { boardRows.filter { $0.state == .needsYou }.count }

    /// Runs while the app is in front and connected. `fast` is for a screen that shows the board.
    func watchBoard(fast: Bool) async {
        while !Task.isCancelled {
            await refreshBoard()
            do { try await Task.sleep(for: .seconds(fast ? 5 : 20)) } catch { return }
        }
    }

    func refreshBoardSoon() {
        guard boardTask == nil else { return }
        boardTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            self?.boardTask = nil
            await self?.refreshBoard()
        }
    }

    func refreshBoard(everything: Bool = false) async {
        guard !demo, foreground, state == .connected, let socket, socket.sessionAuthority else { return }
        let connection = connectionGeneration
        let names = visibleBots.map(\.name)
        let answers = await withTaskGroup(of: (String, JSONValue?).self) { group in
            for name in names { group.addTask { (name, try? await socket.call("session.active_list", ["profile": .string(name)])) } }
            var answers: [String: JSONValue] = [:]
            for await (name, answer) in group { if let answer { answers[name] = answer } }
            return answers
        }
        guard connection == connectionGeneration, self.socket === socket else { return }
        var changed = Set<String>()
        for (name, answer) in answers where board.update(answer, profile: name) { changed.insert(name) }
        observeOpenChat(lastBoardState)
        // Conversation details only matter when a run started or ended, and once a minute for other devices' changes.
        let all = everything || Date().timeIntervalSince(listsReadAt) > 60
        if all { listsReadAt = Date() }
        let wanted = all ? Set(answers.keys) : changed
        for name in wanted.sorted() {
            guard let result = try? await sessionList(name, limit: 30, on: socket), case .array(let rows) = result["sessions"] else { continue }
            guard connection == connectionGeneration, self.socket === socket else { return }
            let conversations = rows.map { Conversation($0, profile: name) }
            recent[name] = conversations
            observeConversations(conversations, baselineProfile: name)
        }
    }

    func observeOpenChat(_ state: AgentBoard.State?) {
        guard let chat = selected, !chat.storedID.isEmpty, hydratedSelection == selectionGeneration else { return }
        board.observe(profile: chat.profile, session: chat.storedID, title: chat.title, state: state)
    }

    func clearFinished() {
        for row in boardRows where row.state == .finished { conversationActivity.markRead(profile: row.profile, id: row.session) }
        historyRevision += 1; scheduleSave()
    }

    /// Runs once each time the connection is ready.
    func connectionReady() {
        if let chat = selected, chat.storedID.isEmpty, let bot = profiles.first(where: { $0.name == chat.profile }) { Task { await openBot(bot) } }
        Task { await deliverWaiting() }
        listsReadAt = .distantPast
        refreshBoardSoon()
        Task { await learnUsername() }
    }

    /// Connections saved by earlier versions have no username. The sign-in form needs it one day.
    private func learnUsername() async {
        guard let connection = activeConnection, connection.mode == "basic", connection.username == nil, let http else { return }
        guard let me = try? await http.request("/api/auth/me"), me["provider"].string == "basic", !me["user_id"].string.isEmpty,
              let index = connections.firstIndex(where: { $0.id == connection.id }) else { return }
        connections[index].username = me["user_id"].string
        if activeConnection?.id == connection.id { activeConnection?.username = me["user_id"].string }
        try? await cache.save(connections, key: "connections")
    }
}
