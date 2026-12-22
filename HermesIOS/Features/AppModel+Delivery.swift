import Foundation

/// Everything that happens to a message after Send: retry, queue, steer, stop.
/// Nothing here resends or releases anything without a tap, except a message the person explicitly left waiting offline.
extension AppModel {
    // MARK: One message

    /// Sends the same message again under its saved ID. Hermes answers with the original if it had arrived after all.
    func retry(_ id: String) async {
        guard !demo, state == .connected, !opening, !sending, let socket, let chat = selected, !chat.runtimeID.isEmpty,
              let index = transcript.messages.firstIndex(where: { $0.id == id }), [.failed, .waiting].contains(transcript.messages[index].delivery) else { return }
        chatError = nil
        var message = transcript.messages.remove(at: index)
        let runs = transcript.running || transcript.lost != nil
        message.delivery = .sending; message.problem = nil; message.intent = runs ? .queue : nil
        if message.submissionID == nil { message.submissionID = UUID().uuidString }
        transcript.messages.append(message)
        if !runs { transcript.executionGeneration = nil; transcript.toolSteps = []; transcript.running = true; transcript.activity = "Thinking…"; transcript.failure = nil }
        await holdingConnection {
            await self.persistNow()
            let selection = self.selectionGeneration
            do {
                for item in message.attachments ?? [] where item.isImage && item.remoteMime == nil {
                    guard let path = item.remotePath else { continue }
                    self.imageCleanup[chat.runtimeID, default: []].append(path)
                    try await socket.attachImage(path, to: chat.runtimeID, profile: chat.profile)
                }
                PushNotifications.shared.expect(message.submissionID, text: message.wireText, in: chat, over: self.http)
                let receipt = try await socket.call("prompt.submit", Self.submission(message, runtime: chat.runtimeID, queued: runs), sessionProfile: chat.profile)
                self.imageCleanup[chat.runtimeID] = nil
                guard selection == self.selectionGeneration else { return }
                self.transcript.accepted(id: message.id, receipt: receipt)
                await self.releaseAttachments(of: message.id)
            } catch {
                guard selection == self.selectionGeneration, self.socket === socket else { return }
                let delivery = self.transcript.submissionFailed(id: message.id, error: error)
                if delivery == .failed { PushNotifications.shared.stopExpecting(message.submissionID, over: self.http) }
                if delivery == .uncertain, self.state == .connected { self.reattachSelected() }
            }
            await self.persistNow()
        }
    }

    /// Puts the text back in the message field, as long as nothing else is being written there.
    func editUnsent(_ id: String) {
        guard let message = transcript.messages.first(where: { $0.id == id }), message.delivery != .confirmed else { return }
        guard draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { toast = "Send or clear your current draft first."; return }
        draft = message.text; attachmentDrafts[draftKey] = message.attachments
        transcript.messages.removeAll { $0.id == id }
        if let files = message.attachments { draft = message.text.replacingOccurrences(of: "\n\n" + files.map { "📎 " + $0.name }.joined(separator: "\n"), with: "") }
        draftChanged()
    }

    func discardUnsent(_ id: String) {
        guard let message = transcript.messages.first(where: { $0.id == id }), [.failed, .waiting, .uncertain].contains(message.delivery) else { return }
        transcript.messages.removeAll { $0.id == id }
        for item in message.attachments ?? [] { Task { await cache.removeAttachment(item.id) } }
        scheduleSave()
    }

    func releaseAttachments(of id: String) async {
        guard let message = transcript.messages.first(where: { $0.id == id }), message.delivery == .confirmed else { return }
        for item in message.attachments ?? [] { await cache.removeAttachment(item.id) }
    }

    static func submission(_ message: ChatMessage, runtime: String, queued: Bool) -> JSONValue {
        var body: [String: JSONValue] = ["session_id": .string(runtime), "text": .string(message.wireText)]
        if let id = message.submissionID { body["submission_id"] = .string(id) }
        if queued { body["queued"] = true }
        if let images = message.attachments?.submitted, !images.isEmpty { body["attachments"] = .array(images) }
        return .object(body)
    }

    /// Keeps the connection open in the background until the current send is answered.
    private func holdingConnection(_ work: @MainActor () async -> Void) async {
        let connection = connectionGeneration
        sending = true
        let lease = BackgroundLease(name: "Send message to Hermes") { [weak self] in
            guard let self, connection == self.connectionGeneration, !self.connectionWanted else { return }
            self.suspendConnection()
        }
        await work()
        lease.end()
        guard connection == connectionGeneration else { return }
        sending = false
        if !connectionWanted { suspendConnection() } else if state != .connected { startReconnect() }
    }

    // MARK: Written offline

    /// Offered only where the message has a chat to go to, and only for text: files need a connection.
    var canSendLater: Bool {
        !demo && !voiceActive && status != .connected && state != .connected && attachments.isEmpty
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && selected?.storedID.isEmpty == false
    }

    func sendLater() {
        guard canSendLater else { return }
        var message = ChatMessage(role: "user", text: draft.trimmingCharacters(in: .whitespacesAndNewlines), delivery: .waiting, submissionID: UUID().uuidString)
        message.createdAt = Date()
        transcript.messages.append(message)
        draft = ""; draftChanged()
        Task { await persistNow() }
    }

    /// Runs once per connection. Messages older than an hour stay put and ask first.
    func deliverWaiting() async {
        let connection = connectionGeneration
        guard let socket, state == .connected else { return }
        for chatKey in (workspace.waiting ?? []).sorted() {
            if let chat = selected, key(chat.profile, chat.storedID) == chatKey {
                for message in transcript.messages where message.delivery == .waiting && !message.needsConfirmation() { await retry(message.id) }
                continue
            }
            guard var chat = await loadChat(chatKey) else { workspace.waiting?.remove(chatKey); continue }
            for message in chat.messages where message.delivery == .waiting && !message.needsConfirmation() {
                guard connection == connectionGeneration, self.socket === socket, state == .connected else { return }
                // Opened meanwhile: the chat on screen owns its messages.
                if let open = selected, key(open.profile, open.storedID) == chatKey { return }
                var sent = message
                sent.delivery = .sending
                func save() { if let index = chat.messages.firstIndex(where: { $0.id == sent.id }) { chat.messages[index] = sent; store(chat) } }
                save()
                do {
                    let live = try await socket.call("session.resume", ["profile": .string(chat.profile), "session_id": .string(chat.storedID), "omit_messages": true, "close_on_disconnect": false])
                    guard !live["session_id"].string.isEmpty else { throw RPCFailure("Hermes didn’t open this chat.", code: 4000) }
                    PushNotifications.shared.expect(sent.submissionID, text: sent.wireText, in: chat, over: http)
                    _ = try await socket.call("prompt.submit", Self.submission(sent, runtime: live["session_id"].string, queued: true), sessionProfile: chat.profile)
                    sent.delivery = .confirmed
                } catch {
                    let failure = error as? RPCFailure
                    sent.delivery = failure?.alreadyAdmitted == true ? .confirmed : failure?.rejectsPromptBeforeAdmission == true ? .failed : .uncertain
                    sent.problem = sent.delivery == .failed ? failure?.message : nil
                    if sent.delivery == .failed { PushNotifications.shared.stopExpecting(sent.submissionID, over: http) }
                }
                if let open = selected, key(open.profile, open.storedID) == chatKey { reattachSelected(); return }
                save()
            }
        }
    }

    // MARK: During a run

    /// Queue waits for the current run to end. Steer hands the same saved message to the run already going.
    func directTurn(steer: Bool) async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, attachments.isEmpty, let chat = selected, let socket, transcript.running, !sending, !controlBusy,
              socket.sessionAuthority, state == .connected else { return }
        let selection = selectionGeneration
        controlBusy = true
        defer { controlBusy = false }
        var message = ChatMessage(role: "user", text: text, delivery: .sending, submissionID: UUID().uuidString, intent: steer ? .steer : .queue)
        message.createdAt = Date()
        transcript.messages.append(message)
        draft = ""; chatError = nil; draftChanged()
        await persistNow()
        do {
            PushNotifications.shared.expect(message.submissionID, text: text, in: chat, over: http)
            let receipt = try await socket.call("prompt.submit", Self.submission(message, runtime: chat.runtimeID, queued: true), sessionProfile: chat.profile)
            guard selection == selectionGeneration else { return }
            transcript.accepted(id: message.id, receipt: receipt)
            if steer, receipt["status"].string == "queued" { await handToRun(admission: receipt["admission_id"].string, submission: message.submissionID ?? "", text: text, chat: chat, on: socket) }
            else if steer, let index = transcript.messages.firstIndex(where: { $0.id == message.id }) { transcript.messages[index].intent = nil }   // the run had just ended
        } catch {
            guard selection == selectionGeneration else { return }
            let delivery = transcript.submissionFailed(id: message.id, error: error)
            if delivery == .failed { PushNotifications.shared.stopExpecting(message.submissionID, over: http) }
            if delivery == .uncertain, state == .connected, self.socket === socket { reattachSelected() }
        }
        scheduleSave()
    }

    private func handToRun(admission: String, submission: String, text: String, chat: ChatSnapshot, on socket: HermesSocket) async {
        let selection = selectionGeneration
        do {
            _ = try await socket.call("prompt.steer_queued", ["session_id": .string(chat.runtimeID), "admission_id": .string(admission)], sessionProfile: chat.profile)
            PushNotifications.shared.expect(submission, text: text, in: chat, over: http, steering: true)
            if selection == selectionGeneration { transcript.queued.removeAll { $0.id == admission } }
        } catch let refusal as RPCFailure where refusal.rejectsPromptBeforeAdmission {
            guard selection == selectionGeneration else { return }
            transcript.moveToQueue(submissionID: submission)
            if refusal.reason != "admission_started" { toast = "This step can’t take instructions. Your message is next in the queue." }
        } catch { if selection == selectionGeneration, state == .connected, self.socket === socket { reattachSelected() } }
    }

    /// Stop never waits for another control. Before Hermes has named the run, it is sent as soon as it does.
    func interrupt() async {
        guard let chat = selected, transcript.running else { return }
        guard !demo, state == .connected, let socket else {
            chatError = "Stop didn’t reach Hermes because it isn’t connected. The run may still be going."; return
        }
        stopping = true; chatError = nil
        if socket.sessionAuthority, transcript.executionGeneration == nil { stopRequested = true; return }
        stopRequested = false
        let selection = selectionGeneration
        do {
            var body = try Transcript.control(chat.runtimeID, generation: transcript.executionGeneration, authority: socket.sessionAuthority).object
            // Stop means stop: messages in the queue wait for a decision instead of starting next.
            let holds = transcript.supportsHold && !transcript.queued.isEmpty
            if holds { body["hold_queue"] = true }
            let result = try await socket.call("session.interrupt", .object(body), sessionProfile: chat.profile, timeout: 15)
            guard selection == selectionGeneration else { return }
            if holds, result["hold_stored"] == .bool(false) { chatError = "Stopped. If Hermes restarts, the queue may start by itself." }
        } catch {
            guard selection == selectionGeneration else { return }
            stopping = false
            if (error as? RPCFailure)?.code == -2 { chatError = "Hermes hasn’t confirmed Stop. Tap Stop again." } else { controlFailure(error) }
        }
    }

    /// Called when the run changes while a Stop waits for its number.
    func continueStop() {
        guard transcript.running else { stopRequested = false; stopping = false; return }
        guard transcript.executionGeneration != nil else { return }
        stopRequested = false
        Task { await interrupt() }
    }

    // MARK: Queue

    @discardableResult private func control(_ method: String, _ extra: [String: JSONValue] = [:]) async -> JSONValue? {
        guard let chat = selected, !chat.runtimeID.isEmpty, state == .connected, let socket else { chatError = "Reconnect to change the queue."; return nil }
        let selection = selectionGeneration
        do {
            let result = try await socket.call(method, .object(extra.merging(["session_id": .string(chat.runtimeID)]) { a, _ in a }), sessionProfile: chat.profile)
            guard selection == selectionGeneration else { return nil }
            chatError = nil
            return result
        } catch let refusal as RPCFailure where refusal.reason == "admission_started" {
            if selection == selectionGeneration { toast = "Already started. It’s no longer in the queue."; reattachSelected() }
        } catch { if selection == selectionGeneration { controlFailure(error) } }
        return nil
    }

    func removeQueued(_ item: Transcript.Queued) async {
        guard await control("prompt.cancel", ["admission_id": .string(item.id)]) != nil else { return }
        transcript.queued.removeAll { $0.id == item.id }
        PushNotifications.shared.stopExpecting(item.submissionID, over: http)
    }

    /// Hermes files the edited message at the end of the queue, under a new ID.
    @discardableResult func editQueued(_ item: Transcript.Queued, text: String) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        guard text != item.text else { return true }
        let submission = UUID().uuidString, chat = selected
        guard await control("prompt.replace_queued", ["admission_id": .string(item.id), "submission_id": .string(submission), "text": .string(text)]) != nil else { return false }
        PushNotifications.shared.stopExpecting(item.submissionID, over: http)
        if let chat { PushNotifications.shared.expect(submission, text: text, in: chat, over: http) }
        return true
    }

    func steerQueued(_ item: Transcript.Queued) async {
        guard let chat = selected, let socket, state == .connected else { return }
        var message = ChatMessage(role: "user", text: item.text, submissionID: item.submissionID, intent: .steer)
        message.createdAt = Date()
        transcript.messages.append(message)
        await handToRun(admission: item.id, submission: item.submissionID, text: item.text, chat: chat, on: socket)
    }

    func sendHeldQueue() async {
        if await control("prompt.resume_queue") != nil { transcript.queueHeld = false }
    }

    func discardQueue() async { for item in transcript.queued { await removeQueued(item) } }

    /// Confirms a run that a restart cut off. Only a tap reaches this: some of its actions may already have happened.
    func settleLostRun(discardingQueue: Bool) async {
        guard let lost = transcript.lost, !controlBusy else { return }
        controlBusy = true
        defer { controlBusy = false }
        if discardingQueue {
            await discardQueue()
            guard transcript.queued.isEmpty else { return }
        }
        if await control("prompt.resolve_unknown", ["admission_id": .string(lost.id), "execution_generation": .number(Double(lost.generation))]) != nil {
            if transcript.lost == lost { transcript.lost = nil }
            await refreshCompletedHistory()
        }
    }
}
