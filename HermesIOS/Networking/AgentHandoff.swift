import Foundation

/// Gives an agent one message in a new chat without opening the app: the Share sheet, Siri and Shortcuts.
/// The chat and the submission ID are kept between attempts, so trying again never sends the message twice.
@MainActor
final class AgentHandoff {
    struct File: Identifiable, Sendable {
        let id = UUID()
        var name: String
        var mimeType: String
        /// A private copy, read only while it is being sent: extensions have little memory.
        var url: URL
        var size: Int
        var isImage: Bool { DraftAttachment(name: name, mimeType: mimeType, size: size).isImage }
    }

    enum Failure: LocalizedError, Equatable {
        case notSent(String)
        case unconfirmed(String)

        var errorDescription: String? {
            switch self {
            case .notSent(let reason): "Not sent. \(reason)"
            case .unconfirmed(let agent): "Hermes didn’t confirm that \(agent) got this. Trying again won’t send it twice."
            }
        }
    }

    let choice: AgentDirectory.Choice
    private let server: AgentDirectory.Server
    private let installation: String
    private let submission = UUID().uuidString
    private var chat = ""
    /// The complete message, once every file is on the server.
    private var prompt: String?
    private var asked = false

    init?(to choice: AgentDirectory.Choice, in directory: AgentDirectory) {
        guard let server = directory.server(of: choice) else { return nil }
        self.choice = choice; self.server = server; installation = directory.installation
    }

    /// True when the server will tell this iPhone about the reply.
    var alerts: Bool { server.alerts }

    func send(_ text: String, files: [File] = [], within limit: Duration = .seconds(150)) async throws {
        let http = HermesHTTP(SavedConnection(id: server.id, name: server.name, endpoint: server.endpoint, mode: server.mode))
        let socket = HermesSocket()
        defer { socket.close(); http.invalidate() }
        // Closing the connection makes whatever is still waiting fail, so the limit always ends the attempt.
        let timer = Task { try await Task.sleep(for: limit); socket.close(); http.invalidate() }
        defer { timer.cancel() }
        var submitting = false
        do {
            try await socket.open(http: http)
            let session = try await openChat(on: socket)
            if prompt == nil { prompt = try await attach(files, to: session, on: socket) + (text.isEmpty ? Self.question(about: files) : text) }
            guard let prompt else { return }
            await expect(prompt, over: http)
            asked = true; submitting = true
            _ = try await socket.call("prompt.submit", ["session_id": .string(session), "text": .string(prompt), "submission_id": .string(submission)],
                                      sessionProfile: choice.profile)
        } catch let refusal as RPCFailure where refusal.alreadyAdmitted {
            return
        } catch {
            let refusal = error as? RPCFailure
            // Only Hermes' own refusal of this very message proves that an earlier attempt didn't arrive either.
            guard !asked || (submitting && refusal?.rejectsPromptBeforeAdmission == true) else { throw Failure.unconfirmed(choice.name) }
            // Nothing was asked in this chat yet: the next attempt starts clean, without files attached twice.
            chat = ""; prompt = nil; asked = false
            if refusal?.code == 401 { throw Failure.notSent("Open Hermes PK and sign in again.") }
            throw Failure.notSent(refusal.map { $0.code == -1 ? "Hermes can’t be reached. Check Tailscale." : $0.message } ?? "Hermes can’t be reached. Check Tailscale.")
        }
    }

    private func openChat(on socket: HermesSocket) async throws -> String {
        if chat.isEmpty {
            let created = try await socket.call("session.create", ["close_on_disconnect": false, "profile": .string(choice.profile)])
            chat = created["stored_session_id"].string
            guard !chat.isEmpty, !created["session_id"].string.isEmpty else { throw RPCFailure("Hermes didn’t open a new chat.") }
            return created["session_id"].string
        }
        let resumed = try await socket.call("session.resume", ["profile": .string(choice.profile), "session_id": .string(chat), "omit_messages": true,
                                                              "close_on_disconnect": false])
        return resumed["session_id"].string
    }

    /// Uploads the files and returns what the message must say about them.
    private func attach(_ files: [File], to session: String, on socket: HermesSocket) async throws -> String {
        var references = ""
        for file in files {
            let content = try await Task.detached(priority: .userInitiated) { "data:\(file.mimeType);base64," + (try Data(contentsOf: file.url)).base64EncodedString() }.value
            let result = try await socket.call("file.attach", ["session_id": .string(session), "name": .string(file.name), "data_url": .string(content)],
                                               sessionProfile: choice.profile, timeout: 90)
            guard result["attached"].bool, !result["path"].string.isEmpty else { throw RPCFailure("Hermes didn’t accept \(file.name).") }
            if file.isImage {
                _ = try await socket.call("image.attach", ["session_id": .string(session), "path": .string(URL(fileURLWithPath: result["path"].string).absoluteString)],
                                          sessionProfile: choice.profile)
            } else {
                guard !result["ref_text"].string.isEmpty else { throw RPCFailure("Hermes didn’t confirm \(file.name).") }
                references += result["ref_text"].string + "\n\n"
            }
        }
        return references
    }

    private static func question(about files: [File]) -> String {
        files.allSatisfy(\.isImage) ? "What do you see in these images?" : "Look at these files."
    }

    /// Asks the server for an alert when the reply is ready. The message goes out with or without it.
    private func expect(_ prompt: String, over http: HermesHTTP) async {
        guard server.alerts else { return }
        _ = try? await http.request("/api/plugins/hermes-ios-push/expected", method: "PUT", body: [
            "installation_id": .string(installation), "connection_id": .string(server.id.uuidString), "profile": .string(choice.profile),
            "session_id": .string(chat), "submission_id": .string(submission), "digest": .string(NotificationEnvelope.digest(prompt))
        ])
    }
}
