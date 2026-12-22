import Foundation

/// The words of an alert, composed on the iPhone from its kind and the decrypted content.
public struct NotificationText: Equatable, Sendable {
    public var title: String
    public var subtitle = ""
    public var body: String
    /// The exact command this alert is about. Only then may it offer to approve.
    public var command: String?

    /// `time` writes a time of day the way this iPhone does.
    public init?(_ envelope: NotificationEnvelope, _ content: NotificationContent,
                 time: (Date) -> String = { $0.formatted(date: .omitted, time: .shortened) }) {
        let agent = content.agent
        guard !agent.isEmpty else { return nil }
        title = agent
        let deadline = content.deadline.flatMap { $0 > 0 ? "Answer by " + time(Date(timeIntervalSince1970: $0)) : nil }
        switch envelope.kind {
        case .approval:
            title = agent + " needs your approval"
            subtitle = deadline ?? content.conversation
            if let shown = content.command, !shown.isEmpty {
                body = shown
                // The prompt inside the encrypted content must be the one the answer will go to.
                if let prompt = envelope.promptID, prompt == content.prompt { command = shown }
            } else { body = "Open the chat to read the full command." }
        case .question:
            title = agent + " has a question"
            subtitle = content.conversation
            body = content.preview.isEmpty ? "Open the chat to answer." : content.preview
        case .answer:
            title = agent + " needs your answer"
            subtitle = content.conversation
            body = "Open the chat to continue."
        case .expired: body = "Time ran out, so nothing was approved."
        case .unanswered: body = "Time ran out for its question."
        case .failed:
            subtitle = content.conversation
            body = "Couldn’t finish. Open the chat to see why."
        case .restarted: body = "Hermes restarted before this finished. Open the chat to check."
        case .turn, .tool:
            subtitle = content.conversation
            body = content.preview.isEmpty ? "Reply ready." : content.preview
        case .test, .clear: return nil
        }
    }
}

/// An approval someone answers from its alert. Built only from an alert this iPhone decrypted.
public struct NotificationApproval: Equatable, Sendable {
    /// Added to the alert's payload by the notification extension, never by a server.
    public static let payloadKey = "hermes_approval"
    public static let category = "HERMES_APPROVAL"

    public enum Answer: String, Sendable { case approveOnce = "approve-once", deny
        public var choice: String { self == .approveOnce ? "once" : "deny" }
    }

    public enum Outcome: Equatable, Sendable {
        case sent, alreadyAnswered, closed, changed, unreachable, unconfirmed

        /// Nil when there is nothing to add: the agent carries on.
        public var message: String? {
            switch self {
            case .sent: nil
            case .alreadyAnswered: "This was already answered, so your tap changed nothing."
            case .closed: "This request is no longer open. Your tap approved nothing."
            case .changed: "The command isn’t the one in this alert, so nothing was approved. Open the chat to read it."
            case .unreachable: "Couldn’t reach Hermes, so your answer wasn’t sent. Open the chat to answer."
            case .unconfirmed: "Hermes didn’t confirm your answer. Open the chat to check."
            }
        }
    }

    public let target: NotificationTarget
    public let promptID: String
    public let command: String

    public init?(_ payload: JSONValue) {
        let added = payload[Self.payloadKey]
        guard let target = NotificationTarget(payload), let envelope = NotificationEnvelope(payload), envelope.kind == .approval,
              let prompt = envelope.promptID, prompt == added["prompt_id"].string, !added["command"].string.isEmpty else { return nil }
        self.target = target; promptID = prompt; command = added["command"].string
    }

    /// What `session.resume` says about this request now. Approve only the command the person read.
    public func check(_ resumed: JSONValue) -> Result<Int, Refusal> {
        guard let open = resumed["prompts"].array.first(where: { $0["kind"].string == "approval" && $0["prompt_id"].string == promptID }) else { return .failure(.closed) }
        guard open["command"].string.trimmingCharacters(in: .whitespacesAndNewlines) == command else { return .failure(.changed) }
        return .success(open["execution_generation"].int)
    }
    public enum Refusal: Error { case closed, changed }
}
