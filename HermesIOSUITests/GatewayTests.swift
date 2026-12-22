import XCTest

/// The app against a real Hermes gateway with a fake model, through a proxy that breaks the network on demand.
/// Start it first with `scripts/gateway_fixture/fixture.sh start`, then run with TEST_RUNNER_HERMES_IOS_FIXTURE=1.
@MainActor
final class GatewayTests: XCTestCase {
    private var app: XCUIApplication!
    private var composer: XCUIElement { app.textFields["chat-composer"] }

    override func setUp() async throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["HERMES_IOS_FIXTURE"] == "1" else {
            throw XCTSkip("Start scripts/gateway_fixture/fixture.sh and set TEST_RUNNER_HERMES_IOS_FIXTURE=1.")
        }
        try await control("set?mode=pass&delay=0&clear=1")
        app = XCUIApplication()
        app.launchArguments = ["--integration-test"]
        app.launch()
        signInIfNeeded()
        waitForStatus("Connected to Hermes")
    }

    override func tearDown() async throws {
        if app != nil { _ = try? await control("set?mode=pass&delay=0") }
    }

    // MARK: Messages

    func testLostConfirmationNeverSendsTwice() async throws {
        startChat()
        try await control("set?mode=dropack&clear=1")
        let text = send("ACK")
        XCTAssertTrue(reply(to: text).waitForExistence(timeout: 40))
        XCTAssertEqual(sent(text).count, 1)
        XCTAssertFalse(app.otherElements["message-failed"].exists)
        let ids = Set(try await submissions(of: text).map(\.id))
        XCTAssertEqual(ids.count, 1, "The same message must keep its ID")
    }

    func testMessageThatNeverLeftCanBeRetried() async throws {
        startChat()
        try await control("set?mode=dropsend&clear=1")
        let text = send("RETRY")
        let retry = app.buttons["message-retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 40))
        capture("50-not-received")
        XCTAssertFalse(reply(to: text).exists, "Nothing is sent again without a tap")
        waitForStatus("Connected to Hermes")
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: retry)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed)
        retry.tap()
        XCTAssertTrue(reply(to: text).waitForExistence(timeout: 40))
        XCTAssertEqual(sent(text).count, 1)
        let calls = try await submissions(of: text)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(Set(calls.map(\.id)).count, 1, "A retry reuses the ID")
    }

    func testMessageWrittenOfflineWaitsAndSendsOnce() async throws {
        startChat()
        XCTAssertTrue(reply(to: send("BEFORE")).waitForExistence(timeout: 40))
        try await control("set?mode=refuse&clear=1")
        waitForStatus("Offline · Saved copy")
        let text = send("OFFLINE")
        XCTAssertTrue(app.otherElements["message-waiting"].waitForExistence(timeout: 10))
        capture("51-waiting-to-send")
        app.terminate(); app.launch()
        XCTAssertTrue(sent(text).firstMatch.waitForExistence(timeout: 20), "A waiting message survives a relaunch")
        try await control("set?mode=pass")
        XCTAssertTrue(reply(to: text).waitForExistence(timeout: 60))
        XCTAssertEqual(sent(text).count, 1)
        let calls = try await submissions(of: text)
        XCTAssertEqual(calls.count, 1)
    }

    func testReopensOnTheAgentAndChatLeftOpen() async throws {
        choose(agent: "research")
        startChat()
        let text = send("REOPEN")
        XCTAssertTrue(reply(to: text).waitForExistence(timeout: 40))
        try await control("set?delay=0.6")
        app.terminate(); app.launch()
        XCTAssertTrue(sent(text).firstMatch.waitForExistence(timeout: 20))
        waitForStatus("Connected to Hermes")
        XCTAssertTrue(app.buttons["switch-profile"].label.contains("Research"))
        XCTAssertEqual(sent(text).count, 1)
        try await control("set?delay=0")
        choose(agent: "default")
    }

    // MARK: Queue, stop and steer

    func testQueuedMessageIsVisibleAndRunsNext() async throws {
        startChat()
        send("SLOW9")
        let next = queue("NEXT")
        XCTAssertTrue(app.buttons["queue"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["queue"].label.contains(next))
        capture("52-queued")
        XCTAssertTrue(reply(to: next).waitForExistence(timeout: 60))
        XCTAssertFalse(app.buttons["queue"].exists)
        XCTAssertEqual(sent(next).count, 1)
    }

    func testStopKeepsTheQueueUntilAsked() async throws {
        startChat()
        send("SLOW40")
        let next = queue("HELD")
        XCTAssertTrue(app.buttons["queue"].waitForExistence(timeout: 10))
        app.buttons["send-message"].tap()
        let resume = app.buttons["held-send"]
        XCTAssertTrue(resume.waitForExistence(timeout: 20))
        capture("53-queue-held")
        XCTAssertFalse(reply(to: next).exists)
        resume.tap()
        XCTAssertTrue(reply(to: next).waitForExistence(timeout: 40))
    }

    func testRestartedRunIsReportedAndCanContinue() async throws {
        startChat()
        send("SLOW60")
        XCTAssertTrue(assistant.firstMatch.waitForExistence(timeout: 30))
        try await control("crash", timeout: 120)
        let proceed = app.buttons["lost-continue"]
        XCTAssertTrue(proceed.waitForExistence(timeout: 60))
        capture("54-hermes-restarted")
        proceed.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: proceed)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 30), .completed)
        let text = send("AFTER")
        XCTAssertTrue(reply(to: text).waitForExistence(timeout: 40))
    }

    // MARK: Side chats

    func testSideChatDoesNotInterruptAndSurvivesARelaunch() async throws {
        startChat()
        let main = send("SLOW15")
        XCTAssertTrue(assistant.firstMatch.waitForExistence(timeout: 30))
        let question = ask("SIDE")
        XCTAssertTrue(app.otherElements["side-chat-answered"].firstMatch.waitForExistence(timeout: 60))
        capture("55-side-chat")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Fixture reply")).firstMatch.exists)
        app.buttons["Close side chats"].tap()
        XCTAssertEqual(sent(question).count, 0, "A side question stays out of the chat")
        app.terminate(); app.launch()
        let pill = app.buttons.matching(identifier: "side-chat-pill").matching(NSPredicate(format: "label CONTAINS %@", question)).firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 20))
        // Another agent's chat must not show it, and reopening this chat must.
        waitForStatus("Connected to Hermes")
        choose(agent: "studio")
        XCTAssertFalse(pill.exists)
        choose(agent: "default")
        app.buttons[main].tap()   // the chat, under Recent
        XCTAssertTrue(pill.waitForExistence(timeout: 20))
        // Readable without a connection.
        try await control("set?mode=refuse")
        waitForStatus("Offline · Saved copy")
        pill.tap()
        XCTAssertTrue(app.otherElements["side-chat-answered"].firstMatch.waitForExistence(timeout: 10))
        capture("56-side-chat-offline")
    }

    func testSideChatCutOffIsReported() async throws {
        startChat()
        let text = send("BEFORE")
        XCTAssertTrue(reply(to: text).waitForExistence(timeout: 40))
        ask("SLOW30")
        XCTAssertTrue(app.otherElements["side-chat-waiting"].firstMatch.waitForExistence(timeout: 20))
        try await control("set?cut=1")
        XCTAssertTrue(app.otherElements["side-chat-lost"].firstMatch.waitForExistence(timeout: 30))
        capture("57-side-chat-lost")
        XCTAssertTrue(app.buttons["Ask again"].exists)
    }

    // MARK: Requests and connection

    func testApprovalNamesTheCommandAndCanBeDenied() async throws {
        startChat()
        send("APPROVE")
        let deny = app.buttons["approval-deny"]
        XCTAssertTrue(deny.waitForExistence(timeout: 40))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "rm -rf ./fixture-disposable-folder")).firstMatch.exists)
        capture("58-approval")
        startChat()
        XCTAssertTrue(app.buttons["now-default"].waitForExistence(timeout: 20), "The Workspace lists the chat that waits")
        capture("59-now-needs-you")
        app.buttons["now-default"].tap()
        XCTAssertTrue(deny.waitForExistence(timeout: 20))
        deny.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: deny)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 20), .completed)
        XCTAssertTrue(assistant.firstMatch.waitForExistence(timeout: 30))
    }

    func testReasonHermesIsUnreachableIsShown() async throws {
        startChat()
        let text = send("CACHED")
        XCTAssertTrue(reply(to: text).waitForExistence(timeout: 40))
        try await control("set?mode=refuse")
        let banner = app.descendants(matching: .any)["connection-banner"].firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 30))
        capture("60-hermes-starting")
        XCTAssertTrue(sent(text).firstMatch.exists, "The saved chat stays readable")
        app.buttons["switch-profile"].tap()
        XCTAssertTrue(app.buttons["quick-profile-research"].waitForExistence(timeout: 5))
        capture("61-agents-offline")
        app.buttons["return-to-chat"].firstMatch.tap()
        try await control("set?mode=pass")
        waitForStatus("Connected to Hermes")
        XCTAssertFalse(banner.exists)
    }

    // MARK: Helpers

    private var assistant: XCUIElementQuery { app.descendants(matching: .any).matching(identifier: "assistant-message") }
    private func reply(to text: String) -> XCUIElement {
        assistant.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Fixture reply", text)).firstMatch
    }
    private func sent(_ text: String) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: "user-message").matching(NSPredicate(format: "label CONTAINS %@", text))
    }

    private func signInIfNeeded() {
        guard app.buttons["Connect to Hermes"].waitForExistence(timeout: 4) else { return }
        app.buttons["Connect to Hermes"].tap()
        let address = app.textFields["Hermes address"]
        XCTAssertTrue(address.waitForExistence(timeout: 3))
        address.tap(); address.typeText("http://127.0.0.1:19335")
        let user = app.textFields["Username"]
        user.tap(); user.typeText("audit-user")
        let password = app.secureTextFields["Password"]
        password.tap(); password.typeText("audit-local-only\n")
        XCTAssertTrue(composer.waitForExistence(timeout: 40))
        // iOS may offer to save the password. A relaunch dismisses that without saving it.
        app.terminate(); app.launch()
    }

    private func waitForStatus(_ status: String, file: StaticString = #filePath, line: UInt = #line) {
        let there = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", status), object: app.buttons["switch-profile"])
        XCTAssertEqual(XCTWaiter.wait(for: [there], timeout: 45), .completed, "Expected “\(status)”", file: file, line: line)
    }

    private func startChat() {
        app.buttons["new-chat"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["now"].firstMatch.waitForExistence(timeout: 20))
    }

    @discardableResult private func send(_ word: String) -> String {
        let text = type(word)
        app.buttons["send-message"].tap()
        return text
    }

    /// Queues a message behind the reply that is running.
    private func queue(_ word: String) -> String {
        XCTAssertTrue(assistant.firstMatch.waitForExistence(timeout: 30))
        let text = type(word)
        app.buttons["queue-draft"].tap()
        return text
    }

    private func type(_ word: String) -> String {
        let text = word + " " + UUID().uuidString.prefix(6)
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        composer.tap(); composer.typeText(text)
        return text
    }

    @discardableResult private func ask(_ word: String) -> String {
        app.buttons["message-actions"].tap()
        XCTAssertTrue(app.buttons["new-side-chat"].waitForExistence(timeout: 5))
        app.buttons["new-side-chat"].tap()
        let field = app.descendants(matching: .any)["side-question"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let text = word + " " + UUID().uuidString.prefix(6)
        field.tap(); field.typeText(text)
        app.buttons["ask-side-question"].tap()
        return text
    }

    private func choose(agent: String) {
        app.buttons["switch-profile"].tap()
        let row = app.buttons["quick-profile-" + agent]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        row.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 20))
        waitForStatus("Connected to Hermes")
    }

    private struct Submission: Decodable { let method: String?; let submission_id: String?; let text: String?; var id: String { submission_id ?? "" } }
    private func submissions(of text: String) async throws -> [Submission] {
        try JSONDecoder().decode([Submission].self, from: try await control("calls")).filter { $0.method == "prompt.submit" && $0.text == text }
    }

    @discardableResult private func control(_ command: String, timeout: TimeInterval = 10) async throws -> Data {
        try await URLSession.shared.data(for: URLRequest(url: URL(string: "http://127.0.0.1:19336/" + command)!, timeoutInterval: timeout)).0
    }

    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name; shot.lifetime = .keepAlways
        add(shot)
    }
}
