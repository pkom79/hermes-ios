import Foundation
import Security

/// The servers and agents that the Share sheet, Siri and Shortcuts can give work to. The app saves it whenever its
/// own list changes. It holds names and addresses, never a credential.
struct AgentDirectory: Codable, Equatable, Sendable {
    struct Agent: Codable, Equatable, Sendable {
        var profile: String
        var name: String
    }

    struct Server: Codable, Equatable, Sendable {
        var id: UUID
        var name: String
        var endpoint: Endpoint
        var mode: String
        /// Alerts are on: the server may tell this iPhone when the reply is ready.
        var alerts: Bool
        var agents: [Agent]
    }

    struct Choice: Identifiable, Hashable, Sendable {
        var server: UUID
        var profile: String
        var name: String
        /// Only when several servers make the name ambiguous.
        var serverName: String?

        var id: String { server.uuidString + "|" + profile }
        var label: String { serverName.map { "\(name) (\($0))" } ?? name }
    }

    var installation: String
    var servers: [Server]
    /// The agent open in the app.
    var current: String?

    var choices: [Choice] {
        servers.flatMap { server in
            server.agents.map { Choice(server: server.id, profile: $0.profile, name: $0.name, serverName: servers.count > 1 ? server.name : nil) }
        }
    }

    func choice(_ id: String?) -> Choice? { choices.first { $0.id == id } }
    func server(of choice: Choice) -> Server? { servers.first { $0.id == choice.server } }

    /// Agents a person may mean by these words: the exact name first, then names that contain them.
    func matches(_ words: String) -> [Choice] {
        let wanted = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return choices }
        func same(_ text: String) -> Bool { text.compare(wanted, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        let exact = choices.filter { same($0.name) || same($0.profile) }
        guard exact.isEmpty else { return exact }
        return choices.filter { $0.name.localizedStandardContains(wanted) || $0.profile.localizedStandardContains(wanted) }
    }
}

/// Kept in the keychain group shared by the app and its extensions, like the widgets' figures: no App Group needed.
enum AgentDirectoryStore {
    private static func query() -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "org.hermesios.agent-directory",
                                    kSecAttrAccount as String: "agents"]
        if let group = Bundle.main.object(forInfoDictionaryKey: "HermesSharedKeychainGroup") as? String, !group.isEmpty, !group.contains("$(") {
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }

    static func read() -> AgentDirectory? {
        var query = query()
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(AgentDirectory.self, from: data)
    }

    static func save(_ directory: AgentDirectory) {
        guard let data = try? JSONEncoder().encode(directory) else { return }
        let query = query()
        guard SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound else { return }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}
