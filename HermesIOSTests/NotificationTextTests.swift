import XCTest
@testable import HermesIOSCore

final class NotificationTextTests: XCTestCase {
    private let connection = "0F6F1A5C-6B0E-4D2B-9C55-1A2B3C4D5E6F"

    private func payload(_ kind: String, prompt: String? = nil, session: String = "local-1") -> JSONValue {
        var hermes: [String: JSONValue] = ["version": 1, "event_id": "e1", "connection_id": .string(connection), "profile": "finance",
                                           "session_id": .string(session), "kind": .string(kind)]
        if let prompt { hermes["prompt_id"] = .string(prompt) }
        return ["hermes": .object(hermes)]
    }

    private func text(_ kind: String, _ content: NotificationContent, prompt: String? = nil) throws -> NotificationText? {
        NotificationText(try XCTUnwrap(NotificationEnvelope(payload(kind, prompt: prompt))), content) { _ in "4:58 PM" }
    }

    func testAnApprovalShowsTheExactCommandAndItsDeadline() throws {
        let content = NotificationContent(agent: "Finance", conversation: "Invoices", preview: "", command: "rm -rf ./old", prompt: "p1", deadline: 1_800_000_000)
        let shown = try XCTUnwrap(text("approval", content, prompt: "p1"))
        XCTAssertEqual(shown.title, "Finance needs your approval")
        XCTAssertEqual(shown.subtitle, "Answer by 4:58 PM")
        XCTAssertEqual(shown.body, "rm -rf ./old")
        XCTAssertEqual(shown.command, "rm -rf ./old")
    }

    func testAnApprovalWithoutItsCommandOrWithAnotherPromptCantBeAnsweredFromTheAlert() throws {
        let long = NotificationContent(agent: "Finance", conversation: "", preview: "", command: "", prompt: "p1")
        XCTAssertEqual(try text("approval", long, prompt: "p1")?.body, "Open the chat to read the full command.")
        XCTAssertNil(try text("approval", long, prompt: "p1")?.command)
        let moved = NotificationContent(agent: "Finance", conversation: "", preview: "", command: "ls", prompt: "p1")
        XCTAssertNil(try text("approval", moved, prompt: "p2")?.command, "the clear identifier isn't the encrypted one")
        XCTAssertNil(try text("approval", moved)?.command)
    }

    func testEveryKindSaysWhatHappened() throws {
        let content = NotificationContent(agent: "Finance", conversation: "Invoices", preview: "All paid.")
        let plain = NotificationContent(agent: "Finance", conversation: "", preview: "")
        for (kind, title, body) in [("turn", "Finance", "All paid."), ("tool", "Finance", "All paid."), ("question", "Finance has a question", "All paid."),
                                    ("answer", "Finance needs your answer", "Open the chat to continue."), ("failed", "Finance", "Couldn’t finish. Open the chat to see why."),
                                    ("expired", "Finance", "Time ran out, so nothing was approved."), ("restarted", "Finance", "Hermes restarted before this finished. Open the chat to check.")] {
            let shown = try XCTUnwrap(text(kind, content), kind)
            XCTAssertEqual(shown.title, title, kind); XCTAssertEqual(shown.body, body, kind); XCTAssertNil(shown.command, kind)
        }
        XCTAssertEqual(try text("turn", plain)?.body, "Reply ready.")
        XCTAssertEqual(try text("question", plain)?.body, "Open the chat to answer.")
        XCTAssertNil(try text("test", content)); XCTAssertNil(try text("clear", content))
        XCTAssertNil(try text("turn", NotificationContent(agent: "", conversation: "", preview: "x")), "without a name the generic alert stays")
    }

    private func approval(kind: String = "approval", prompt: String = "p1", added: JSONValue = ["prompt_id": "p1", "command": "rm -rf ./old"]) -> NotificationApproval? {
        var fields = payload(kind, prompt: prompt).object
        fields[NotificationApproval.payloadKey] = added
        return NotificationApproval(.object(fields))
    }

    func testOnlyADecryptedApprovalCanBeAnswered() {
        XCTAssertEqual(approval()?.command, "rm -rf ./old")
        XCTAssertNil(approval(kind: "turn")); XCTAssertNil(approval(prompt: "p2"))
        XCTAssertNil(approval(added: .null)); XCTAssertNil(approval(added: ["prompt_id": "p1", "command": ""]))
    }

    func testTheAnswerGoesOnlyToTheSameCommandStillWaiting() throws {
        let approval = try XCTUnwrap(approval())
        func resumed(_ prompt: String, _ command: String, kind: String = "approval") -> JSONValue {
            ["prompts": [["kind": .string(kind), "prompt_id": .string(prompt), "execution_generation": 4, "command": .string(command)]]]
        }
        XCTAssertEqual(try approval.check(resumed("p1", "rm -rf ./old\n")).get(), 4)
        XCTAssertThrowsError(try approval.check(resumed("p1", "rm -rf /")).get()) { XCTAssertEqual($0 as? NotificationApproval.Refusal, .changed) }
        for other in [resumed("p2", "rm -rf ./old"), resumed("p1", "rm -rf ./old", kind: "clarify"), ["prompts": []], [:]] as [JSONValue] {
            XCTAssertThrowsError(try approval.check(other).get()) { XCTAssertEqual($0 as? NotificationApproval.Refusal, .closed) }
        }
    }

    func testAnswersNeverGrantMoreThanOnce() {
        XCTAssertEqual(NotificationApproval.Answer.approveOnce.choice, "once")
        XCTAssertEqual(NotificationApproval.Answer.deny.choice, "deny")
        XCTAssertNil(NotificationApproval.Outcome.sent.message)
        for outcome in [NotificationApproval.Outcome.alreadyAnswered, .closed, .changed, .unreachable, .unconfirmed] { XCTAssertNotNil(outcome.message) }
    }

    func testTheDigestMatchesTheServer() {
        // hashlib.sha256("hello there".encode()).hexdigest()
        XCTAssertEqual(NotificationEnvelope.digest("  hello \n there "), "12998c017066eb0d2a70b94e6ed3192985855ce390f321bbdb832022888bd251")
        XCTAssertEqual(NotificationEnvelope.digest(" \n "), "")
    }
}
