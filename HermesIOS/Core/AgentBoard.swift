import Foundation

/// What every agent is doing, from `session.active_list`. Nothing is guessed: an agent that could not be
/// read keeps its last known state, and `checkedAt` says how old the picture is.
struct AgentBoard: Equatable, Sendable {
    enum State: Int, Comparable, Sendable {
        case needsYou, working, finished
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }
    struct Live: Equatable, Sendable { var id: String; var title: String; var state: State; var started: Date }
    struct Row: Identifiable, Equatable, Sendable {
        var profile: String
        var session: String
        var title: String
        var state: State
        var preview: String
        var updated: Date?
        var id: String { profile + ":" + session }
        var conversation: Conversation {
            Conversation(["id": .string(session), "title": .string(title), "preview": .string(preview),
                          "last_active": .number(updated?.timeIntervalSince1970 ?? 0)], profile: profile)
        }
    }
    private(set) var live: [String: [Live]] = [:]
    private(set) var checkedAt: Date?

    /// Returns true when a run of this agent ended or appeared, so its conversation list is worth reading again.
    @discardableResult mutating func update(_ payload: JSONValue, profile: String, at date: Date = Date()) -> Bool {
        let rows = payload["sessions"].array.compactMap { row -> Live? in
            let state: State
            switch row["status"].string {
            case "waiting": state = .needsYou
            case "working", "starting": state = .working
            default: return nil
            }
            let id = row["session_key"].string.isEmpty ? row["id"].string : row["session_key"].string
            guard !id.isEmpty else { return nil }
            return Live(id: id, title: row["title"].string, state: state, started: Date(timeIntervalSince1970: row["started_at"].double))
        }
        let before = Set((live[profile] ?? []).map(\.id))
        live[profile] = rows.isEmpty ? nil : rows
        checkedAt = date
        return before != Set(rows.map(\.id))
    }

    /// The open conversation is known exactly from its own events, sooner than the next check.
    mutating func observe(profile: String, session: String, title: String, state: State?) {
        var rows = live[profile] ?? []
        let old = rows.first { $0.id == session }
        guard old?.state != state else { return }
        rows.removeAll { $0.id == session }
        if let state { rows.append(Live(id: session, title: title, state: state, started: old?.started ?? Date())) }
        live[profile] = rows.isEmpty ? nil : rows
    }

    mutating func keep(_ profiles: Set<String>) { live = live.filter { profiles.contains($0.key) } }

    func state(_ profile: String) -> State? { live[profile]?.map(\.state).min() }

    /// Needs you first, then working, then finished and not opened yet, newest first.
    func rows(_ conversations: [Conversation], visible: Set<String>, unread: (Conversation) -> Bool) -> [Row] {
        let known = Dictionary(conversations.map { ($0.profile + ":" + $0.id, $0) }, uniquingKeysWith: { a, b in a.updated >= b.updated ? a : b })
        var running = Set<String>()
        var rows: [Row] = []
        for (profile, sessions) in live where visible.contains(profile) {
            for session in sessions {
                let row = known[profile + ":" + session.id]
                rows.append(Row(profile: profile, session: session.id, title: session.title.isEmpty ? row?.title ?? "" : session.title,
                                state: session.state, preview: row?.preview ?? "", updated: row?.updated ?? session.started))
                running.insert(profile + ":" + session.id)
            }
        }
        for (key, row) in known where visible.contains(row.profile) && !running.contains(key) && unread(row) {
            rows.append(Row(profile: row.profile, session: row.id, title: row.title, state: .finished, preview: row.preview, updated: row.updated))
        }
        return rows.sorted { a, b in
            if a.state != b.state { return a.state < b.state }
            let first = a.updated ?? .distantPast, second = b.updated ?? .distantPast
            return first == second ? a.id < b.id : first > second
        }
    }
}
