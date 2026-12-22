import XCTest
@testable import HermesIOSCore

/// Rows below are the shapes Hermes 1.0.8 returned on 2026-12-21 (scripts/gateway_fixture).
final class DeliveryTests: XCTestCase {
    private func row(_ role: String, _ text: String, id: Int, sent: String? = nil, kind: String? = nil) -> JSONValue {
        var body: [String: JSONValue] = ["role": .string(role), "text": .string(text), "row_id": .number(Double(id))]
        if let sent { body["display_metadata"] = ["submission_id": .string(sent)] }
        if let kind { body["display_kind"] = .string(kind) }
        return .object(body)
    }
    private func pending(_ status: String, _ text: String, sent: String, admission: String = "a", generation: Int? = nil, steering: Bool = false) -> JSONValue {
        ["admission_id": .string(admission), "status": .string(status), "input_id": .string(sent), "text": .string(text), "steering": .bool(steering),
         "execution_generation": generation.map { .number(Double($0)) } ?? .null, "controls": status == "queued" ? ["steer", "replace"] : []]
    }
    private func message(_ text: String, sent: String, delivery: ChatMessage.Delivery = .uncertain, intent: ChatMessage.Intent? = nil) -> ChatMessage {
        .init(id: "local-" + sent, role: "user", text: text, delivery: delivery, submissionID: sent, intent: intent)
    }

    func testTheSameWordsSentEarlierNeverConfirmANewMessage() {
        var t = Transcript(messages: [message("yes", sent: "new")])
        t.hydrate(["running": false, "pending": [], "messages": [row("user", "yes", id: 1, sent: "old"), row("assistant", "Done", id: 2)]])
        XCTAssertEqual(t.messages.map(\.text), ["yes", "Done", "yes"])
        XCTAssertEqual(t.messages.last?.delivery, .failed)
        XCTAssertEqual(t.messages.last?.id, "local-new")
    }

    func testHistoryConfirmsByIDAndKeepsTheBubbleWithItsAttachments() {
        var sent = message("Look at this\n\n📎 plan.pdf", sent: "s1")
        sent.attachments = [DraftAttachment(name: "plan.pdf", mimeType: "application/pdf", size: 10)]
        var t = Transcript(messages: [sent])
        t.hydrate(["running": false, "pending": [], "messages": [row("user", "@file:/tmp/plan.pdf\n\nLook at this", id: 7, sent: "s1"), row("assistant", "Read it", id: 8)]])
        XCTAssertEqual(t.messages.count, 2)
        XCTAssertEqual(t.messages[0].id, "local-s1")
        XCTAssertEqual(t.messages[0].delivery, .confirmed)
        XCTAssertEqual(t.messages[0].text, "Look at this\n\n📎 plan.pdf")
    }

    func testHistoryAloneNeverReportsAMessageAsNotReceived() {
        var t = Transcript(messages: [message("Hi", sent: "s1")])
        t.hydrate(["messages": [row("user", "Other", id: 1, sent: "s0")]])
        XCTAssertEqual(t.messages.last?.delivery, .uncertain)
    }

    func testAMessageStillInTheQueueIsReceived() {
        var t = Transcript(messages: [message("Start", sent: "s1")])
        t.hydrate(["running": true, "execution_generation": 3, "pending": [pending("started", "Start", sent: "s1", generation: 3)], "messages": []])
        XCTAssertEqual(t.messages.map(\.delivery), [.confirmed])
    }

    func testQueuedMessageMovesToTheQueueThenJoinsTheConversationWhenItStarts() {
        var t = Transcript(messages: [message("First", sent: "s1", delivery: .confirmed), message("Next", sent: "s2", delivery: .sending, intent: .queue)])
        t.running = true
        t.accepted(id: "local-s2", receipt: ["admission_id": "a2", "status": "queued", "execution_generation": .null])
        XCTAssertEqual(t.messages.map(\.text), ["First"])
        XCTAssertEqual(t.queued.map(\.id), ["a2"])
        t.apply(["type": "session.info", "payload": ["running": true, "execution_generation": 1, "queue_held": false,
            "pending": [pending("started", "First", sent: "s1", generation: 1), pending("queued", "Next", sent: "s2", admission: "a2")]]])
        XCTAssertEqual(t.queued.map(\.text), ["Next"])
        XCTAssertTrue(t.supportsHold)
        t.apply(["type": "message.complete", "execution_generation": 1, "payload": ["text": "Done", "status": "complete", "outcome": "completed"]])
        t.apply(["type": "session.info", "payload": ["running": true, "execution_generation": 2, "pending": [pending("started", "Next", sent: "s2", admission: "a2", generation: 2)]]])
        XCTAssertEqual(t.messages.map(\.text), ["First", "Done", "Next"])
        XCTAssertTrue(t.queued.isEmpty)
        t.hydrate(["messages": [row("user", "First", id: 1, sent: "s1"), row("assistant", "Done", id: 2), row("user", "Next", id: 3, sent: "s2")]])
        XCTAssertEqual(t.messages.count, 3)
    }

    func testOrdinarySendBrieflyQueuedKeepsItsBubble() {
        var t = Transcript(messages: [message("Hi", sent: "s1", delivery: .sending)])
        t.running = true
        t.accepted(id: "local-s1", receipt: ["admission_id": "a", "status": "queued"])
        t.apply(["type": "session.info", "payload": ["running": false, "pending": [pending("queued", "Hi", sent: "s1")]]])
        XCTAssertEqual(t.messages.map(\.text), ["Hi"])
    }

    func testCancellingAQueuedMessageDoesNotEndTheRunningTurn() {
        var t = Transcript()
        t.apply(["type": "message.start", "execution_generation": 4, "payload": [:]])
        t.apply(["type": "message.delta", "payload": ["text": "Working"]])
        t.queued = [Transcript.Queued(pending("queued", "Later", sent: "s2", admission: "a2"))]
        for outcome in ["cancelled", "steered"] as [JSONValue] {
            t.apply(["type": "message.complete", "payload": ["text": "", "content": "", "admission_id": "a2", "outcome": outcome]])
        }
        XCTAssertTrue(t.running)
        XCTAssertEqual(t.executionGeneration, 4)
        XCTAssertTrue(t.messages[0].streaming)
        XCTAssertTrue(t.queued.isEmpty)
        // A person's Stop reports the same outcome, but with a turn status.
        t.apply(["type": "message.complete", "execution_generation": 4, "payload": ["text": "Working", "outcome": "cancelled", "status": "interrupted"]])
        XCTAssertFalse(t.running)
    }

    func testRestartKeepsThePartialReplyAndReportsTheLostRun() {
        var t = Transcript(messages: [message("Book it", sent: "s1", delivery: .confirmed), .init(id: "partial", role: "assistant", text: "I have already", streaming: true)])
        let snapshot: JSONValue = ["running": false, "queue_held": false, "pending": [pending("unknown", "Book it", sent: "s1", generation: 5), pending("queued", "Then this", sent: "s2", admission: "b")],
                                   "messages": [row("user", "Book it", id: 1, sent: "s1")]]
        t.recover(snapshot, events: [], latestSequence: 0)
        XCTAssertEqual(t.lost, .init(id: "a", generation: 5, submissionID: "s1", text: "Book it"))
        XCTAssertEqual(t.queued.map(\.text), ["Then this"])
        XCTAssertEqual(t.messages.map(\.text), ["Book it", "I have already"])
        XCTAssertTrue(t.messages[1].interrupted)
        XCTAssertFalse(t.messages[1].streaming)
        t.hydrate(["running": false, "pending": [], "messages": [row("user", "Book it", id: 1, sent: "s1"), row("assistant", "This turn did not complete.", id: 2, kind: "failed_turn")]])
        XCTAssertNil(t.lost)
        XCTAssertEqual(t.messages.map(\.text), ["Book it", "I have already", "This turn did not complete."])
        XCTAssertTrue(t.messages[2].isNotice)
    }

    func testSteeredTextStaysVisibleAndIsMatchedOnceItReachesTheHistory() {
        var t = Transcript(messages: [message("Go", sent: "s1", delivery: .confirmed), message("Shorter", sent: "s2", delivery: .confirmed, intent: .steer)])
        t.hydrate(["running": true, "execution_generation": 1, "messages": [row("user", "Go", id: 1, sent: "s1")],
                   "pending": [pending("started", "Go", sent: "s1", generation: 1), pending("started", "Shorter", sent: "s2", admission: "b", steering: true)]])
        XCTAssertEqual(t.messages.map(\.text), ["Go", "Shorter"])
        XCTAssertEqual(t.messages[1].intent, .steer)
        XCTAssertEqual(t.steering, ["s2"])
        t.running = false
        t.hydrate(["messages": [row("user", "Go", id: 1, sent: "s1"), row("user", "Shorter", id: 3, kind: "steer"), row("assistant", "Short", id: 4)]])
        XCTAssertEqual(t.messages.map(\.id), ["local-s1", "local-s2", "row-4"])
        XCTAssertEqual(t.messages[1].intent, .steer)
    }

    func testLocalMessagesStayBelowARebuiltTurn() {
        var t = Transcript(messages: [message("Go", sent: "s1", delivery: .confirmed), message("Lost one", sent: "s9")])
        t.recover(["running": true, "execution_generation": 1, "pending": [pending("started", "Go", sent: "s1", generation: 1)], "messages": [row("user", "Go", id: 1, sent: "s1")]],
                  events: [["type": "message.start", "seq": 1, "execution_generation": 1, "payload": [:]], ["type": "message.delta", "seq": 2, "payload": ["text": "Hello"]]], latestSequence: 2)
        XCTAssertEqual(t.messages.map(\.text), ["Go", "Hello", "Lost one"])
        XCTAssertEqual(t.messages.last?.delivery, .failed)
    }

    func testARepeatedIDWithOtherTextCountsAsReceived() {
        var t = Transcript(messages: [message("Hi", sent: "s1", delivery: .sending)])
        XCTAssertEqual(t.submissionFailed(id: "local-s1", error: RPCFailure("admission_conflict", code: 4001, reason: "admission_conflict")), .confirmed)
    }

    func testOfflineMessageAsksAgainAfterAnHourAndSurvivesTheCache() throws {
        var waiting = message("Later", sent: "s1", delivery: .waiting)
        waiting.createdAt = Date(timeIntervalSinceNow: -60)
        XCTAssertFalse(waiting.needsConfirmation())
        XCTAssertTrue(waiting.needsConfirmation(at: Date(timeIntervalSinceNow: 3600)))
        XCTAssertEqual(try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(waiting)), waiting)
        var t = Transcript(messages: [waiting])
        t.hydrate(["running": false, "pending": [], "messages": []])
        XCTAssertEqual(t.messages, [waiting])
        XCTAssertEqual(try JSONDecoder().decode(ChatMessage.self, from: Data(#"{"id":"a","role":"user","text":"old"}"#.utf8)).delivery, .confirmed)
    }
}

final class SideChatTests: XCTestCase {
    func testRepliesReachTheirQuestionInAnyOrderAndConversation() throws {
        var sides = SideChats()
        let a = sides.ask("One?", in: "studio:1"), b = sides.ask("Two?", in: "finance:2")
        sides.answer("t2", text: "Second")
        sides.accepted(a, task: "t1", in: "studio:1"); sides.accepted(b, task: "t2", in: "finance:2")
        sides.answer("t1", text: "First")
        XCTAssertEqual(sides["studio:1"].map(\.answer), ["First"])
        XCTAssertEqual(sides["finance:2"].map(\.answer), ["Second"])
        XCTAssertEqual(sides.unread("finance:2"), 1)
        sides.markRead("finance:2")
        let restored = try JSONDecoder().decode(SideChats.self, from: JSONEncoder().encode(sides))
        XCTAssertEqual(restored["finance:2"], sides["finance:2"])
        XCTAssertEqual(restored.unread("finance:2"), 0)
    }

    func testAClosedConnectionNeverLeavesASideChatWaiting() {
        var sides = SideChats()
        let id = sides.ask("Still there?", in: "studio:1")
        sides.accepted(id, task: "t1", in: "studio:1")
        sides.connectionLost()
        XCTAssertEqual(sides["studio:1"].first?.state, .lost)
        sides.answer("t1", text: "Late but here")
        XCTAssertEqual(sides["studio:1"].first?.state, .answered)
        sides.connectionLost()
        XCTAssertEqual(sides["studio:1"].first?.state, .answered)
        sides.remove(id, in: "studio:1")
        XCTAssertTrue(sides["studio:1"].isEmpty)
    }
}

final class AgentBoardTests: XCTestCase {
    private func live(_ id: String, _ status: String) -> JSONValue { ["session_key": .string(id), "title": .string(id), "status": .string(status), "started_at": 10] }

    func testNeedsYouComesFirstThenWorkingThenFinished() {
        var board = AgentBoard()
        XCTAssertTrue(board.update(["sessions": [live("s1", "working"), live("s9", "idle")]], profile: "studio"))
        XCTAssertFalse(board.update(["sessions": [live("s1", "working")]], profile: "studio"))
        board.update(["sessions": [live("f1", "waiting")]], profile: "finance")
        board.update(["sessions": [live("h1", "waiting")]], profile: "hidden")
        let done = Conversation(["id": "s2", "title": "Report", "last_reply": "Finished it", "last_active_at": 500], profile: "studio")
        let running = Conversation(["id": "s1", "title": "Draft", "last_active_at": 600], profile: "studio")
        let rows = board.rows([done, running], visible: ["studio", "finance"]) { _ in true }
        XCTAssertEqual(rows.map(\.id), ["finance:f1", "studio:s1", "studio:s2"])
        XCTAssertEqual(rows.map(\.state), [.needsYou, .working, .finished])
        XCTAssertEqual(rows[2].preview, "Finished it")
        XCTAssertEqual(rows[2].conversation.profile, "studio")
        XCTAssertEqual(board.state("finance"), .needsYou)
        XCTAssertTrue(board.update(["sessions": []], profile: "studio"))
        XCTAssertNil(board.state("studio"))
    }

    func testTheOpenConversationUpdatesTheBoardAtOnce() {
        var board = AgentBoard()
        board.observe(profile: "studio", session: "s1", title: "Draft", state: .working)
        XCTAssertEqual(board.state("studio"), .working)
        board.observe(profile: "studio", session: "s1", title: "Draft", state: .needsYou)
        XCTAssertEqual(board.state("studio"), .needsYou)
        board.observe(profile: "studio", session: "s1", title: "Draft", state: nil)
        XCTAssertNil(board.state("studio"))
    }
}
