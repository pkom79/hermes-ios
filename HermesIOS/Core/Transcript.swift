import Foundation

/// A display projection only. Hermes owns messages, context, memory and execution.
public struct Transcript: Sendable {
    public struct ToolStep: Identifiable, Equatable, Sendable {
        public enum State: Sendable { case running, completed, stopped }
        public var id: String
        public var name: String
        public var state: State
        public var title: String {
            switch name {
            case "terminal": "Command"
            case "web_search": "Web search"
            case "web_extract", "browse": "Web consultation"
            case "read_file": "Read file"
            case "write_file", "patch": "File modification"
            case "clarify": "Question"
            default: name.replacingOccurrences(of: "_", with: " ")
            }
        }
    }
    /// A message Hermes holds until the current run ends.
    public struct Queued: Identifiable, Equatable, Sendable {
        /// Hermes' admission ID: what every queue action refers to.
        public var id: String
        public var submissionID: String
        public var text: String
        public var canSteer: Bool
        public var canEdit: Bool
        init(_ row: JSONValue) {
            id = row["admission_id"].string; submissionID = row["input_id"].string; text = row["text"].string
            let controls = row["controls"].array.map(\.string)
            canSteer = controls.contains("steer"); canEdit = controls.contains("replace")
        }
    }
    /// A run Hermes lost in a restart. It never resumes by itself, and nothing queued behind it can start
    /// until someone confirms, because some of its actions may already have happened.
    public struct Lost: Equatable, Sendable {
        public var id: String
        public var generation: Int
        public var submissionID: String
        public var text: String
    }
    public var executionGeneration: Int?
    public var sideReplies: [String: String] = [:]
    public var queued: [Queued] = []
    public var queuedMessages: [String] { queued.map(\.text) }
    /// Stop keeps the queue waiting instead of starting the next message.
    public var queueHeld = false
    public var supportsHold = false
    public var lost: Lost?
    /// Submission IDs handed to the running turn, not yet read by it.
    public var steering: Set<String> = []
    public var pendingPrompts: [JSONValue] = []

    /// - Parameter live: true for a queue change during the open connection, when a queued message that starts
    ///   has no bubble yet. A resume snapshot carries it in the history instead.
    public mutating func restoreControls(_ snapshot: JSONValue, live: Bool = false) {
        if case .array(let entries) = snapshot["pending"] {
            let visible = entries.filter { $0["display_kind"].string != "hidden" }
            queued = visible.filter { $0["status"].string == "queued" && !$0["text"].string.isEmpty }.map(Queued.init)
            lost = entries.first { $0["status"].string == "unknown" }.map {
                Lost(id: $0["admission_id"].string, generation: $0["execution_generation"].int, submissionID: $0["input_id"].string, text: $0["text"].string)
            }
            steering = Set(visible.filter { $0["steering"].bool }.map { $0["input_id"].string })
            settle(visible, live: live)
            if queued.isEmpty { queueHeld = false }
        }
        if case .bool(let held) = snapshot["queue_held"] { supportsHold = true; queueHeld = held && !queued.isEmpty }
        if case .number = snapshot["execution_generation"] {
            executionGeneration = snapshot["running"].bool ? snapshot["execution_generation"].int : nil
        }
        if case .array(let prompts) = snapshot["prompts"] {
            pendingPrompts = prompts
            projectPrompts()
        }
    }

    /// Matches the server's queue to the saved submission IDs.
    private mutating func settle(_ rows: [JSONValue], live: Bool) {
        let behind = queueHeld || rows.contains { ["started", "unknown"].contains($0["status"].string) && !$0["steering"].bool }
        for row in rows {
            let submission = row["input_id"].string
            guard !submission.isEmpty else { continue }
            let waiting = row["status"].string == "queued"
            if let index = messages.firstIndex(where: { $0.submissionID == submission }) {
                messages[index].delivery = .confirmed; messages[index].problem = nil
                if waiting, behind, messages[index].intent != .steer { messages.remove(at: index) }     // the queue shows it
                else if !waiting, !row["steering"].bool { messages[index].intent = nil }
            } else if live, !waiting, row["status"].string == "started", !row["steering"].bool, !row["text"].string.isEmpty,
                      !(messages.last?.role == "user" && messages.last?.text == row["text"].string) {
                // The next queued message starts: it leaves the queue and joins the conversation.
                messages.append(.init(id: "sent-" + submission, role: "user", text: row["text"].string, submissionID: submission))
            }
        }
    }

    /// Hermes took a message. The queue shows it from here on when it has to wait for its turn.
    public mutating func accepted(id: String, receipt: JSONValue) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[index].delivery = .confirmed; messages[index].problem = nil
        if receipt["status"].string == "started", case .number = receipt["execution_generation"], executionGeneration == nil {
            executionGeneration = receipt["execution_generation"].int
        }
        if receipt["status"].string == "queued", messages[index].intent == .queue {
            let message = messages.remove(at: index)
            if !queued.contains(where: { $0.submissionID == message.submissionID }) {
                queued.append(Queued(["admission_id": receipt["admission_id"], "input_id": .string(message.submissionID ?? ""),
                                      "text": .string(message.wireText), "controls": ["steer", "replace"]]))
            }
        } else if messages[index].intent == .queue { messages[index].intent = nil }
    }

    /// The run could not take this instruction. It keeps its place in the queue instead.
    public mutating func moveToQueue(submissionID: String) {
        guard let index = messages.firstIndex(where: { $0.submissionID == submissionID && $0.intent == .steer }) else { return }
        if queued.contains(where: { $0.submissionID == submissionID }) { messages.remove(at: index) } else { messages[index].intent = nil }
    }

    /// Queue entries that have no bubble of their own.
    public var visibleQueue: [Queued] {
        let shown = Set(messages.compactMap(\.submissionID))
        return queued.filter { !shown.contains($0.submissionID) }
    }

    /// Hermes settles a cancelled or steered queue entry with a completion of its own while another turn
    /// keeps running. It carries no turn status, and it must never look like the end of that turn.
    public static func isQueueReceipt(_ event: JSONValue) -> Bool {
        let payload = event["payload"]
        return event["type"].string == "message.complete" && payload["status"].isNull && payload["text"].string.isEmpty
            && ["cancelled", "steered"].contains(payload["outcome"].string)
    }

    /// Drops the current approval. One whose time ran out stays visible as expired: silence never approves anything.
    private mutating func replaceApproval(_ next: JSONValue?) {
        if let old = approval, old["request_id"] != next?["request_id"] {
            let deadline = old["deadline_at"].double
            // Two seconds of tolerance between the clocks of the phone and the server.
            let lapsed = deadline > 0 && Date().timeIntervalSince1970 >= deadline - 2
            if lapsed, answeredApproval != old["request_id"].string { expiredApproval = old }
        }
        if next != nil { expiredApproval = nil }
        approval = next
    }

    private mutating func projectPrompts() {
        if approval?["rpc_id"].isNull != false {
            replaceApproval(pendingPrompts.first { $0["kind"].string == "approval" }.map { item in
                var fields = item.object
                fields["request_id"] = item["prompt_id"]
                return .object(fields)
            })
        }
        if clarification?["rpc_id"].isNull != false {
            clarification = pendingPrompts.first { $0["kind"].string == "clarify" }.map { item in
                var fields = item.object
                fields["qid"] = item["prompt_id"]
                fields["questions"] = [.object(fields)]
                return .object(fields)
            }
        }
    }

    public mutating func settlePrompt(_ id: String) {
        pendingPrompts.removeAll { $0["prompt_id"].string == id }
        projectPrompts()
    }

    public static func control(_ runtime: String, generation: Int?, authority: Bool, text: String? = nil) throws -> JSONValue {
        var body: [String: JSONValue] = ["session_id": .string(runtime)]
        if authority {
            guard let generation else { throw RPCFailure("Waiting for Hermes to confirm the current run.") }
            body["execution_generation"] = .number(Double(generation))
        }
        if let text { body["text"] = .string(text) }
        return .object(body)
    }

    public var messages: [ChatMessage] = []
    public var toolSteps: [ToolStep] = []
    public var lastSequence = 0
    public var running = false
    public var activity: String?
    public var approval: JSONValue?
    /// The last approval request that ran out of time, until the next run or a tap clears it.
    public var expiredApproval: JSONValue?
    /// The request answered on this phone, so a late answer is never shown as expired.
    public var answeredApproval: String?
    public var clarification: JSONValue?
    public var credential: JSONValue?
    public var failure: String?
    public var lastActivityAt = Date()
    /// How many trailing messages exist only on this phone (set by `hydrate`).
    private var localTail = 0

    public func isWaitingForResponse(at date: Date) -> Bool {
        running && approval == nil && clarification == nil && credential == nil
            && ["Thinking…", "In progress…"].contains(activity ?? "")
            && date.timeIntervalSince(lastActivityAt) >= 15
    }

    public init(messages: [ChatMessage] = [], lastSequence: Int = 0) {
        self.messages = messages; self.lastSequence = lastSequence
    }

    /// A lost RPC reply is not a rejected turn. Only native acknowledgement/history
    /// can confirm receipt; unrelated tool events on a shared session cannot.
    @discardableResult
    public mutating func submissionFailed(id: String, error: Error) -> ChatMessage.Delivery? {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return nil }
        guard messages[i].delivery != .confirmed else { return .confirmed }
        let failure = error as? RPCFailure
        if failure?.alreadyAdmitted == true { messages[i].delivery = .confirmed; return .confirmed }
        let rejected = failure?.rejectsPromptBeforeAdmission == true
        messages[i].delivery = rejected ? .failed : .uncertain
        messages[i].problem = rejected ? failure?.message : nil
        // A refused queue or steer message says nothing about the run it was meant for.
        if rejected, messages[i].intent == nil { running = false; activity = nil }
        return messages[i].delivery
    }

    public mutating func apply(_ event: JSONValue) {
        let seq = event["seq"].int
        if seq > 0 {
            guard seq > lastSequence else { return }
            lastSequence = seq
        }
        let p = event["payload"]
        if event["type"].string == "btw.complete" {
            if !p["task_id"].string.isEmpty { sideReplies[p["task_id"].string] = p["text"].string }
            return
        }
        if Self.isQueueReceipt(event) {
            queued.removeAll { $0.id == p["admission_id"].string }
            return
        }
        lastActivityAt = Date()
        if case .number = event["execution_generation"] { executionGeneration = event["execution_generation"].int }
        switch event["type"].string {
        case "session.info":
            if !p["pending"].isNull { restoreControls(p, live: true) }
        case "approval.request", "clarify.request":
            guard !p["prompt_id"].string.isEmpty, case .number = p["execution_generation"] else { return }
            executionGeneration = p["execution_generation"].int
            pendingPrompts.removeAll { $0["prompt_id"] == p["prompt_id"] }
            var prompt = p.object
            prompt["kind"] = event["type"].string == "approval.request" ? "approval" : "clarify"
            pendingPrompts.append(.object(prompt))
            projectPrompts()
        case "approval.settled", "clarify.settled":
            if !p["prompt_id"].string.isEmpty { settlePrompt(p["prompt_id"].string) }
        case "message.start":
            executionGeneration = event["execution_generation"].isNull ? nil : event["execution_generation"].int
            toolSteps = []; expiredApproval = nil
            running = true; failure = nil; activity = "Thinking…"
        case "message.delta":
            guard !p["text"].string.isEmpty else { return }
            running = true; activity = nil
            appendDelta(p["text"].string)
        case "message.interim":
            let text = p["text"].string
            if let index = messages.lastIndex(where: { $0.streaming }) {
                if !text.isEmpty { messages[index].text = text }
                messages[index].streaming = false
            } else if !text.isEmpty { messages.append(.init(role: "assistant", text: text)) }
        case "message.complete":
            pendingPrompts = []; executionGeneration = nil
            let text = p["text"].string
            if let index = messages.lastIndex(where: { $0.streaming }) {
                let interrupted = ["error", "interrupted", "cancelled"].contains(p["status"].string)
                if !text.isEmpty || !interrupted { messages[index].text = text }
                messages[index].streaming = false
                if messages[index].text.isEmpty { messages.remove(at: index) }
            } else if !text.isEmpty, messages.last?.text != text || messages.last?.role != "assistant" {
                messages.append(.init(role: "assistant", text: text))
            }
            running = false; activity = nil; replaceApproval(nil); clarification = nil; credential = nil
            finishOpenTools()
            if p["status"].string == "error" { failure = p["error"].string }
        case "thinking.delta", "reasoning.delta":
            running = true; activity = "Thinking…"
        case "tool.start", "tool.generating":
            running = true
            activity = p["name"].string.isEmpty ? "Using a tool…" : p["name"].string
            if event["type"].string == "tool.start" { updateTool(p, completed: false) }
        case "tool.complete":
            updateTool(p, completed: true)
            activity = running ? (toolSteps.last(where: { $0.state == .running })?.name ?? "Thinking…") : nil
        case "status.update":
            if !p["text"].string.isEmpty { activity = p["text"].string }
        // Interactive prompts arrive as server→client requests (see ServerRequests); only the
        // approval queue snapshot from `session.resume` (`pending_approval`) lives here.
        case "approval.cancelled":
            let ids = p["request_ids"].array
            if let current = approval, current["rpc_id"].isNull,
               ids.isEmpty || ids.contains(current["request_id"]) { approval = nil }
        case "error":
            pendingPrompts = []; executionGeneration = nil
            failure = p["message"].string; running = false; activity = nil; approval = nil; clarification = nil; credential = nil
            finishOpenTools()
            for i in messages.indices { messages[i].streaming = false }
        default: break
        }
    }

    private mutating func updateTool(_ payload: JSONValue, completed: Bool) {
        let id = payload["tool_id"].string, name = payload["name"].string
        guard !id.isEmpty, !name.isEmpty else { return }
        if let index = toolSteps.firstIndex(where: { $0.id == id }) {
            if completed { toolSteps[index].state = .completed }
        } else {
            toolSteps.append(ToolStep(id: id, name: name, state: completed ? .completed : .running))
            if toolSteps.count > 40 { toolSteps.removeFirst(toolSteps.count - 40) }
        }
    }

    private mutating func finishOpenTools() {
        for index in toolSteps.indices where toolSteps[index].state == .running { toolSteps[index].state = .stopped }
    }

    private mutating func appendDelta(_ text: String) {
        guard !text.isEmpty else { return }
        if let i = messages.lastIndex(where: { $0.streaming }) { messages[i].text += text }
        else { messages.append(.init(role: "assistant", text: text, streaming: true)) }
    }

    /// Preserve view identities through hydration so a refresh doesn't recreate every bubble.
    public mutating func hydrate(_ payload: JSONValue) {
        lastActivityAt = Date()
        let old = messages
        var used = Set<String>()
        var projected: [ChatMessage] = []
        // Indexed once, so matching a row is a lookup instead of a scan of every earlier message (hydrate runs after
        // each reply, on the main thread, over histories of up to hundreds of messages).
        var byText: [String: [Int]] = [:]
        var byID: [String: Int] = [:]
        var bySubmission: [String: Int] = [:]
        // Shared sessions carry raw model content and a separate user-facing projection.
        let rows = payload["display_messages"].isNull ? payload["messages"] : payload["display_messages"]
        func submission(_ row: JSONValue) -> String? {
            let id = row["display_metadata"]["submission_id"].string
            return id.isEmpty ? nil : id
        }
        // A server that names submissions settles a message by its ID alone. Text is only compared
        // for messages without one, or with a server that never returns them.
        var carriesPending = false
        if case .array = payload["pending"] { carriesPending = true }
        let namesSubmissions = carriesPending || rows.array.contains { submission($0) != nil }
        for (index, message) in old.enumerated() {
            if let id = message.submissionID { bySubmission[id] = index }
            if !namesSubmissions || message.submissionID == nil || message.intent == .steer {
                byText[message.role + "\u{0}" + message.text, default: []].append(index)
            }
            if byID[message.id] == nil { byID[message.id] = index }
        }
        var cursor: [String: Int] = [:]
        func firstUnused(role: String, text: String) -> Int? {
            let key = role + "\u{0}" + text
            guard let list = byText[key] else { return nil }
            var position = cursor[key] ?? 0
            while position < list.count, used.contains(old[list[position]].id) { position += 1 }
            cursor[key] = position
            return position < list.count ? list[position] : nil
        }
        for row in rows.array {
            let role = row["role"].string
            guard ["user", "assistant"].contains(role), row["display_kind"].string != "hidden" else { continue }
            let text = row["text"].string
            guard !text.isEmpty else { continue }
            let stable = row["row_id"].isNull ? nil : "row-\(row["row_id"].int)"
            let sent = role == "user" ? submission(row) : nil
            // The saved ID first, then the earliest unused message with the same role and text, or with this stable row id.
            var found = sent.flatMap { bySubmission[$0] }
            if found == nil {
                found = firstUnused(role: role, text: text)
                if let stable, let index = byID[stable], old[index].role == role, !used.contains(old[index].id), index < (found ?? Int.max) { found = index }
            }
            let match = found.map { old[$0] }
            let id = match?.id ?? stable ?? UUID().uuidString
            used.insert(id)
            let steered = row["display_kind"].string == "steer"
            var message = ChatMessage(id: id, role: role, text: match?.attachments == nil ? text : match!.text,
                                      submissionID: sent ?? match?.submissionID, intent: steered ? .steer : nil,
                                      isNotice: row["display_kind"].string == "failed_turn")
            message.attachments = match?.attachments
            projected.append(message)
        }
        let inflight = payload["inflight"]
        // `session.history` carries only messages; resume snapshots also carry the live state.
        // Never let a plain history refresh mark a running turn idle or drop a pending card.
        let carriesState = payload.object.keys.contains { ["running", "inflight", "pending_approval"].contains($0) }
        if carriesState { running = payload["running"].bool }
        if !running { finishOpenTools() }
        if !inflight.isNull {
            let user = inflight["user"].string
            if !user.isEmpty, projected.last(where: { $0.role == "user" })?.text != user {
                let previous = old.last { $0.role == "user" && $0.text == user }
                let id = previous?.id ?? UUID().uuidString
                used.insert(id)
                projected.append(.init(id: id, role: "user", text: user))
            }
            let assistant = inflight["assistant"].string
            if !assistant.isEmpty, running {
                let previous = old.last { $0.streaming }
                projected.append(.init(id: previous?.id ?? UUID().uuidString, role: "assistant", text: assistant, streaming: true))
            }
        }
        // The part of a reply that a restart cut off exists only here. Keep it under its question.
        let crashed = payload["pending"].array.first { $0["status"].string == "unknown" }?["input_id"].string
        for (index, m) in old.enumerated() where m.role == "assistant" && !used.contains(m.id) && !m.text.isEmpty {
            guard let question = old[..<index].last(where: { $0.role == "user" && $0.intent == nil }),
                  m.interrupted || (crashed != nil && question.submissionID == crashed),
                  let position = projected.lastIndex(where: { $0.id == question.id }) else { continue }
            var partial = m
            partial.interrupted = true; partial.streaming = false
            used.insert(m.id)
            projected.insert(partial, at: position + 1)
        }
        // Never silently discard a send whose acknowledgement was lost.
        let waiting = Set(payload["pending"].array.map { $0["input_id"].string })
        localTail = 0
        for m in old where !used.contains(m.id) {
            let handed = m.intent == .steer && m.delivery == .confirmed
                && (running || m.submissionID.map(waiting.contains) == true)
            guard m.delivery != .confirmed || handed else { continue }
            var pending = m
            if pending.delivery == .sending || pending.delivery == .uncertain {
                // Hermes listed everything it holds. A named message that is in neither list never arrived.
                let missing = carriesPending && m.submissionID.map { !waiting.contains($0) } == true
                pending.delivery = missing ? .failed : .uncertain
            }
            projected.append(pending); localTail += 1
        }
        messages = projected
        guard carriesState else { return }
        // Live prompts come from server requests (rpc_id); a snapshot only refreshes the queue copy.
        if approval?["rpc_id"].isNull != false { replaceApproval(payload["pending_approval"].isNull ? nil : payload["pending_approval"]) }
        restoreControls(payload)
        activity = running ? "In progress…" : nil
        if !inflight["error"].string.isEmpty { failure = inflight["error"].string }
    }

    /// Rebase a gap onto Hermes' snapshot plus its replay ring. When the current turn's start
    /// is retained, rebuild that tail exactly. Otherwise overlap the retained delta suffix
    /// with the cumulative in-flight text. A completion always replaces the entire answer.
    public mutating func recover(_ payload: JSONValue, events: [JSONValue], latestSequence: Int) {
        hydrate(payload)
        lastSequence = 0
        // Messages that exist only on this phone stay below the rebuilt turn, unless Hermes just named one as that turn.
        var local: [ChatMessage] = []
        if running {
            local = messages.suffix(localTail).filter { $0.delivery != .confirmed || $0.intent != nil }
            messages.removeAll { message in local.contains { $0.id == message.id } }
        }
        defer { messages += local }
        let ordered = events.sorted { $0["seq"].int < $1["seq"].int }
        let turnStart = ordered.lastIndex(where: { $0["type"].string == "message.start" })
        if running, let start = turnStart,
           let user = messages.lastIndex(where: { $0.role == "user" && $0.intent != .steer }) {
            let steered = messages[(user + 1)...].filter { $0.intent == .steer }
            messages.removeSubrange((user + 1)...)
            for event in ordered[start...] { apply(event) }
            messages += steered.filter { row in !messages.contains { $0.id == row.id } }
        } else if running {
            // A snapshot may have no visible user row (for example a background turn).
            // When a start is retained, never mix older turns into that live tail.
            let tail = turnStart.map { ordered[$0...] } ?? ordered[...]
            let deltaText = tail.filter { $0["type"].string == "message.delta" }.map { $0["payload"]["text"].string }.joined()
            if let i = messages.lastIndex(where: { $0.streaming }) {
                messages[i].text = Self.mergeStream(snapshot: messages[i].text, replay: deltaText)
            }
            // Reconcile tools and control cards even after the ring loses message.start.
            // Keep this inside the running branch: an idle snapshot is authoritative,
            // and old lifecycle events must not make a finished turn appear active again.
            for event in tail where ["message.start", "message.complete", "tool.start", "tool.complete", "tool.generating", "approval.cancelled", "error"].contains(event["type"].string) { apply(event) }
        }
        restoreControls(payload)
        for event in ordered where event["type"].string == "btw.complete" {
            let p = event["payload"]
            if !p["task_id"].string.isEmpty { sideReplies[p["task_id"].string] = p["text"].string }
        }
        lastSequence = max(lastSequence, latestSequence)
    }

    public static func mergeStream(snapshot: String, replay: String) -> String {
        if snapshot.hasSuffix(replay) || replay.isEmpty { return snapshot }
        if replay.hasPrefix(snapshot) { return replay }
        // KMP: longest suffix of the snapshot matching a prefix of the retained stream.
        let pattern = Array(replay)
        var prefix = [Int](repeating: 0, count: pattern.count)
        if pattern.count > 1 {
            for i in 1..<pattern.count {
                var j = prefix[i - 1]
                while j > 0 && pattern[i] != pattern[j] { j = prefix[j - 1] }
                if pattern[i] == pattern[j] { j += 1 }
                prefix[i] = j
            }
        }
        var matched = 0
        for character in snapshot {
            while matched > 0 && (matched == pattern.count || pattern[matched] != character) { matched = prefix[matched - 1] }
            if matched < pattern.count && pattern[matched] == character { matched += 1 }
        }
        // No provable overlap: keep the known snapshot until an authoritative completion.
        guard matched > 0 else { return snapshot }
        return snapshot + String(pattern.dropFirst(matched))
    }
}

/// Holds live events while missing events are fetched; sort and deduplicate before dispatch.
public struct ReplayBuffer: Sendable {
    public var held: [JSONValue] = []
    public init() {}
    public mutating func drain(replayed: [JSONValue], after sequence: Int, session: String) -> [JSONValue] {
        let combined = (replayed + held).filter { $0["session_id"].string == session }
        held.removeAll(keepingCapacity: true)
        var seen = Set<Int>()
        return combined.sorted { $0["seq"].int < $1["seq"].int }.filter {
            let seq = $0["seq"].int
            return seq == 0 || (seq > sequence && seen.insert(seq).inserted)
        }
    }
}
