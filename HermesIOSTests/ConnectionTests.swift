import XCTest
@testable import HermesIOSCore

final class ConnectionTests: XCTestCase {
    func testEachFailureNamesItsOwnCause() {
        XCTAssertEqual(ConnectionProblem.classify(RPCFailure("", code: 401)), .signIn)
        XCTAssertEqual(ConnectionProblem.classify(RPCFailure("", code: 403)), .refused)
        for code in [502, 503, 504] { XCTAssertEqual(ConnectionProblem.classify(RPCFailure("", code: code)), .restarting) }
        XCTAssertEqual(ConnectionProblem.classify(URLError(.notConnectedToInternet)), .noInternet)
        XCTAssertEqual(ConnectionProblem.classify(URLError(.timedOut)), .unreachable)
        XCTAssertEqual(ConnectionProblem.classify(URLError(.cannotConnectToHost)), .restarting)
    }

    func testAPhoneWithoutInternetNeverBlamesHermes() {
        XCTAssertEqual(ConnectionProblem.classify(URLError(.timedOut), online: false), .noInternet)
        XCTAssertEqual(ConnectionProblem.classify(URLError(.cannotConnectToHost), online: false), .noInternet)
        XCTAssertEqual(ConnectionProblem.classify(RPCFailure("The channel closed."), online: false), .noInternet)
    }

    func testTailscaleAdviceOnlyForTailscaleAddresses() {
        for host in ["mini.tail1234.ts.net", "100.64.0.1", "100.101.2.3", "100.127.255.255"] { XCTAssertTrue(ConnectionProblem.usesTailscale(host), host) }
        for host in ["hermes.example.com", "100.63.0.1", "100.128.0.1", "192.168.1.4", "100.64.1", "ts.net.example.com"] { XCTAssertFalse(ConnectionProblem.usesTailscale(host), host) }
        XCTAssertTrue(ConnectionProblem.unreachable.advice(host: "100.101.2.3").contains("Tailscale"))
        XCTAssertFalse(ConnectionProblem.unreachable.advice(host: "192.168.1.4").contains("Tailscale"))
    }

    func testRetriesSlowDownAndStayBounded() {
        XCTAssertEqual((1...7).map { ConnectionProblem.unreachable.pause(attempt: $0) }, [1, 2, 4, 8, 16, 20, 20])
        XCTAssertEqual((1...6).map { ConnectionProblem.refused.pause(attempt: $0) }, [5, 10, 20, 40, 60, 60])
    }

    // MARK: Approvals that ran out of time

    private func waiting(deadline: Double) -> Transcript {
        var t = Transcript()
        t.apply(["type": "message.start", "payload": ["execution_generation": 1]])
        t.apply(["type": "approval.request", "payload": ["prompt_id": "r1", "execution_generation": 1, "command": "rm -rf build", "deadline_at": .number(deadline)]])
        return t
    }

    func testAnApprovalNobodyAnsweredIsShownAsExpired() {
        var t = waiting(deadline: Date().timeIntervalSince1970 - 1)
        XCTAssertNotNil(t.approval)
        t.apply(["type": "approval.settled", "payload": ["prompt_id": "r1"]])
        XCTAssertNil(t.approval)
        XCTAssertEqual(t.expiredApproval?["command"].string, "rm -rf build")
        t.apply(["type": "message.start", "payload": ["execution_generation": 2]])
        XCTAssertNil(t.expiredApproval)
    }

    func testAnAnsweredOrEarlySettledApprovalIsNotExpired() {
        var answered = waiting(deadline: Date().timeIntervalSince1970 - 1)
        answered.answeredApproval = "r1"
        answered.apply(["type": "approval.settled", "payload": ["prompt_id": "r1"]])
        XCTAssertNil(answered.expiredApproval)
        var elsewhere = waiting(deadline: Date().timeIntervalSince1970 + 200)
        XCTAssertNotNil(elsewhere.approval)
        elsewhere.apply(["type": "approval.settled", "payload": ["prompt_id": "r1"]])
        XCTAssertNil(elsewhere.expiredApproval)
    }
}
