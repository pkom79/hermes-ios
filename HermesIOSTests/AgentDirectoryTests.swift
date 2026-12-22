import XCTest
@testable import HermesIOSCore

final class AgentDirectoryTests: XCTestCase {
    private let home = UUID(), work = UUID()

    private func directory(servers count: Int = 1) throws -> AgentDirectory {
        let endpoint = try Endpoint("https://hermes.example.ts.net")
        let first = AgentDirectory.Server(id: home, name: "Home", endpoint: endpoint, mode: "basic", alerts: true, agents: [
            .init(profile: "default", name: "Hermes"), .init(profile: "finance", name: "Finance"), .init(profile: "finance-archive", name: "Finance archive")])
        let second = AgentDirectory.Server(id: work, name: "Work", endpoint: endpoint, mode: "token", alerts: false, agents: [.init(profile: "finance", name: "Finance")])
        return AgentDirectory(installation: "phone", servers: Array([first, second].prefix(count)), current: home.uuidString + "|finance")
    }

    func testAnExactNameNeverMeansAnotherAgent() throws {
        XCTAssertEqual(try directory().matches("finance").map(\.profile), ["finance"])
        XCTAssertEqual(try directory().matches(" FINANCE ").map(\.profile), ["finance"])
        XCTAssertEqual(try directory().matches("archive").map(\.profile), ["finance-archive"])
        XCTAssertEqual(try directory().matches("nobody"), [])
        XCTAssertEqual(try directory().matches("").count, 3)
    }

    func testTheSameNameOnTwoServersSaysWhichServer() throws {
        let both = try directory(servers: 2).matches("Finance")
        XCTAssertEqual(both.map(\.label), ["Finance (Home)", "Finance (Work)"])
        XCTAssertEqual(try directory(servers: 2).server(of: both[1])?.mode, "token")
        XCTAssertEqual(try directory().choice(try directory().current)?.label, "Finance", "One server needs no name")
    }

    func testAnAgentThatLeftIsNotOffered() throws {
        var saved = try directory()
        let gone = home.uuidString + "|finance"
        saved.servers[0].agents.removeAll { $0.profile == "finance" }
        XCTAssertNil(saved.choice(gone))
        XCTAssertNil(saved.choice(nil))
        XCTAssertEqual(try JSONDecoder().decode(AgentDirectory.self, from: JSONEncoder().encode(saved)), saved)
    }
}

final class SubmittedImagesTests: XCTestCase {
    func testOnlyImagesOnASharedGatewayAreNamedInTheMessage() throws {
        var photo = DraftAttachment(name: "photo.jpg", mimeType: "image/jpeg", size: 10)
        XCTAssertTrue([photo].submitted.isEmpty, "Nothing to name before the upload")
        photo.remotePath = "/cache/upload.jpg"
        XCTAssertTrue([photo].submitted.isEmpty, "Other gateways keep the image with the chat")
        photo.remoteMime = "image/jpeg"
        let file = DraftAttachment(name: "notes.txt", mimeType: "text/plain", size: 3, remotePath: "/files/notes.txt", remoteReference: "@file:notes.txt")
        XCTAssertEqual([file, photo].submitted, [["path": "/cache/upload.jpg", "mime": "image/jpeg"]])
        // A message saved on the phone sends the same list on a retry after a relaunch.
        let saved = try JSONDecoder().decode([DraftAttachment].self, from: JSONEncoder().encode([file, photo]))
        XCTAssertEqual(saved.submitted, [file, photo].submitted)
    }
}
