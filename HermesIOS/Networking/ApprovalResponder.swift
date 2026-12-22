import Foundation
@preconcurrency import UserNotifications

/// Answers one approval from its alert, on a connection of its own: iOS may have started the app only for this.
@MainActor
enum ApprovalResponder {
    /// iOS allows about 30 seconds in the background. Leave time to say what happened.
    private static let limit: Duration = .seconds(22)

    static func answer(_ answer: NotificationApproval.Answer, to approval: NotificationApproval) async -> NotificationApproval.Outcome {
        guard let connection = (await LocalCache().read([SavedConnection].self, key: "connections") ?? [])
            .first(where: { $0.id == approval.target.connectionID }) else { return .unreachable }
        let http = HermesHTTP(connection), socket = HermesSocket()
        defer { socket.close(); http.invalidate() }
        // Closing the socket makes whatever is still waiting fail, so the limit always ends the attempt.
        let timer = Task { try await Task.sleep(for: limit); socket.close(); http.invalidate() }
        defer { timer.cancel() }
        var asked = false
        do {
            try await socket.open(http: http)
            let resumed = try await socket.call("session.resume", ["profile": .string(approval.target.profile), "session_id": .string(approval.target.sessionID),
                                                                  "omit_messages": true, "close_on_disconnect": false])
            switch approval.check(resumed) {
            case .failure(.closed): return .closed
            case .failure(.changed): return .changed
            case .success(let generation):
                asked = true
                let result = try await socket.call("approval.respond", ["session_id": resumed["session_id"], "prompt_id": .string(approval.promptID),
                                                                       "execution_generation": .number(Double(generation)), "choice": .string(answer.choice)],
                                                   sessionProfile: approval.target.profile)
                switch result["status"].string {
                case "resolved": return .sent
                case "already_resolved": return .alreadyAnswered
                default: return .unconfirmed
                }
            }
        } catch let refusal as RPCFailure where asked && refusal.rejectsPromptBeforeAdmission {
            return .closed
        } catch { return asked ? .unconfirmed : .unreachable }
    }

    /// Tells the person when their tap did not do what it said.
    static func report(_ outcome: NotificationApproval.Outcome, for original: UNNotificationContent) async {
        guard let message = outcome.message else { return }
        let content = UNMutableNotificationContent()
        content.title = original.title; content.body = message; content.sound = .default
        content.threadIdentifier = original.threadIdentifier
        // Tapping it opens the same chat. It carries no command, so it can't be approved from here.
        content.userInfo = original.userInfo.filter { $0.key as? String == "hermes" }
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    static func registerCategory() {
        let approve = UNNotificationAction(identifier: NotificationApproval.Answer.approveOnce.rawValue, title: "Approve once", options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: NotificationApproval.Answer.deny.rawValue, title: "Deny", options: [.destructive])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: NotificationApproval.category, actions: [approve, deny], intentIdentifiers: [],
                                   hiddenPreviewsBodyPlaceholder: "An agent needs your approval", options: [])
        ])
    }
}
