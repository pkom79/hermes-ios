import AppIntents
import Foundation

/// An agent as Siri and Shortcuts see it.
struct AgentEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Agent")
    static let defaultQuery = AgentQuery()

    let id: String
    let name: String

    init(_ choice: AgentDirectory.Choice) { id = choice.id; name = choice.label }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct AgentQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [AgentEntity] {
        (AgentDirectoryStore.read()?.choices ?? []).filter { identifiers.contains($0.id) }.map(AgentEntity.init)
    }
    func entities(matching string: String) async throws -> [AgentEntity] {
        (AgentDirectoryStore.read()?.matches(string) ?? []).map(AgentEntity.init)
    }
    func suggestedEntities() async throws -> [AgentEntity] {
        (AgentDirectoryStore.read()?.choices ?? []).map(AgentEntity.init)
    }
}

/// “Ask Finance with Hermes PK”. Always names the agent and waits for a yes before anything is sent.
struct AskAgentIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask an Agent"
    static let description = IntentDescription("Starts a new chat with one of your agents and sends it your message.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Agent", requestValueDialog: "Which agent?") var agent: AgentEntity
    @Parameter(title: "Message", requestValueDialog: "What’s the message?") var message: String

    static var parameterSummary: some ParameterSummary { Summary("Ask \(\.$agent) \(\.$message)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let directory = AgentDirectoryStore.read(), let choice = directory.choice(agent.id),
              let handoff = AgentHandoff(to: choice, in: directory) else { throw Unavailable() }
        let question: IntentDialog = "Send this to \(agent.name)? “\(message)”"
        if #available(iOS 18.0, *) { try await requestConfirmation(actionName: .send, dialog: question) }
        else { try await requestConfirmation(result: .result(dialog: question), confirmationActionName: .send) }
        // Siri gives an answer about 30 seconds. Leave time to say what happened.
        try await handoff.send(message, within: .seconds(22))
        return .result(dialog: handoff.alerts ? "Sent to \(agent.name). You’ll get an alert with the reply." : "Sent to \(agent.name). The reply will be in Hermes PK.")
    }

    struct Unavailable: LocalizedError, CustomLocalizedStringResourceConvertible {
        var localizedStringResource: LocalizedStringResource { "Open Hermes PK and connect to your server first." }
        var errorDescription: String? { String(localized: localizedStringResource) }
    }
}

struct HermesShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskAgentIntent(), phrases: [
            "Ask \(\.$agent) with \(.applicationName)",
            "Ask \(\.$agent) in \(.applicationName)",
            "Message \(\.$agent) with \(.applicationName)",
            "Ask an agent with \(.applicationName)",
            "Ask \(.applicationName)"
        ], shortTitle: "Ask an Agent", systemImageName: "bubble.left.and.text.bubble.right")
    }
}
