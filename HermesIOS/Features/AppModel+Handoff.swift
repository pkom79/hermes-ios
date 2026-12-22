import Foundation

extension AppModel {
    /// Tells the Share sheet, Siri and Shortcuts which agents exist. Cheap to call: it writes only what changed.
    func publishAgents() {
        guard !demo else { return }
        let saved = publishedAgents ?? AgentDirectoryStore.read()
        let push = PushNotifications.shared
        let servers = connections.map { connection -> AgentDirectory.Server in
            var agents = saved?.servers.first { $0.id == connection.id }?.agents ?? []
            if connection.id == activeConnection?.id, !profiles.isEmpty { agents = visibleBots.map { .init(profile: $0.name, name: $0.title) } }
            return .init(id: connection.id, name: connection.name, endpoint: connection.endpoint, mode: connection.mode,
                         alerts: push.enabled.contains(connection.id) && push.authorized, agents: agents)
        }
        let current = activeConnection.map { $0.id.uuidString + "|" + profile }
        let directory = AgentDirectory(installation: push.installationID, servers: servers, current: current)
        guard directory != saved else { publishedAgents = directory; return }
        AgentDirectoryStore.save(directory)
        publishedAgents = directory
        if directory.choices.map(\.label) != saved?.choices.map(\.label) { HermesShortcuts.updateAppShortcutParameters() }
    }
}
