import Foundation

/// A question asked next to the conversation. Hermes answers it once, to this connection only,
/// and keeps no copy: the phone is the only place the exchange exists.
struct SideChat: Codable, Identifiable, Equatable, Sendable {
    /// `lost` means the connection closed before the reply. Hermes does not send it again.
    enum State: String, Codable, Sendable { case sending, waiting, answered, lost, failed }
    var id = UUID().uuidString
    var task: String?
    var question: String
    var answer: String?
    var askedAt = Date()
    var state = State.sending
    var read = false
    var isOpen: Bool { state == .sending || state == .waiting }
}

/// Side chats of one connection, by conversation. Saved with the workspace, so they survive a relaunch.
struct SideChats: Codable, Equatable, Sendable {
    private(set) var chats: [String: [SideChat]] = [:]
    /// Replies that arrived before Hermes confirmed the question.
    private var early: [String: String] = [:]
    private enum CodingKeys: String, CodingKey { case chats }

    init() {}
    init(from decoder: any Decoder) throws {
        chats = (try? decoder.container(keyedBy: CodingKeys.self).decodeIfPresent([String: [SideChat]].self, forKey: .chats)) ?? [:]
    }

    subscript(_ chat: String) -> [SideChat] { chats[chat] ?? [] }
    func unread(_ chat: String) -> Int { self[chat].filter { $0.state == .answered && !$0.read }.count }

    mutating func ask(_ question: String, in chat: String, at date: Date = Date()) -> String {
        let item = SideChat(question: question, askedAt: date)
        chats[chat, default: []].append(item)
        return item.id
    }

    mutating func accepted(_ id: String, task: String, in chat: String) {
        edit(id, in: chat) { item in
            item.task = task
            if item.state != .answered { item.state = .waiting }
        }
        if let text = early.removeValue(forKey: task) { answer(task, text: text) }
    }

    mutating func failed(_ id: String, in chat: String) { edit(id, in: chat) { $0.state = .failed } }

    /// Finds the question by its task, whatever conversation is on screen. A late reply also settles a lost one.
    mutating func answer(_ task: String, text: String) {
        for (chat, items) in chats {
            guard let index = items.firstIndex(where: { $0.task == task }) else { continue }
            guard items[index].state != .answered else { return }
            chats[chat]?[index].answer = text; chats[chat]?[index].state = .answered
            return
        }
        early[task] = text
    }

    mutating func connectionLost() {
        early = [:]
        for (chat, items) in chats {
            for index in items.indices where items[index].isOpen { chats[chat]?[index].state = .lost }
        }
    }

    mutating func markRead(_ chat: String) {
        for index in self[chat].indices where chats[chat]?[index].state == .answered && chats[chat]?[index].read == false { chats[chat]?[index].read = true }
    }

    mutating func remove(_ id: String, in chat: String) {
        chats[chat]?.removeAll { $0.id == id }
        if chats[chat]?.isEmpty == true { chats[chat] = nil }
    }

    mutating func remove(profile: String) { chats = chats.filter { !$0.key.hasPrefix(profile + ":") } }

    private mutating func edit(_ id: String, in chat: String, _ change: (inout SideChat) -> Void) {
        guard var items = chats[chat], let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index]); chats[chat] = items
    }
}
