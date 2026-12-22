import Foundation

public enum OpeningScreen: String, CaseIterable, Sendable {
    case lastChat, workspace, agents

    public static let preference = "hermes.openingScreen"

    public static func resolve(_ value: String?, hasTarget: Bool) -> Self {
        guard !hasTarget, let value else { return .lastChat }
        return Self(rawValue: value) ?? .lastChat
    }

    public var title: String {
        switch self {
        case .lastChat: "Last chat"
        case .workspace: "Workspace"
        case .agents: "Agents"
        }
    }
}

public struct AgentProfile: Identifiable, Codable, Equatable, Sendable {
    public var id: String { name }
    public var name: String
    public var title: String
    public var detail: String
    public var model: String
    public var provider: String
    public var canonicalID: String?
    public var preview: String
    public var skillCount: Int
    public var pinned: Bool?
    public var hidden: Bool?
    public var hasAvatar: Bool?

    public static func avatarBytes(_ asset: JSONValue) -> Data? {
        guard asset["found"].bool else { return nil }
        let parts = asset["data"].string.split(separator: ",", maxSplits: 1)
        guard parts.count == 2, parts[0].hasPrefix("data:image/"), parts[0].hasSuffix(";base64"),
              let data = Data(base64Encoded: String(parts[1])), !data.isEmpty else { return nil }
        return data
    }

    public init(_ v: JSONValue) {
        name = v["name"].string
        hasAvatar = v["has_avatar"].bool
        let meta = v["ui_meta"]["hermes-bots"]
        title = meta["title"].string
        if title.isEmpty { title = v["display_name"].string }
        if title.isEmpty { title = name == "default" ? "Hermes" : name.capitalized }
        detail = v["description"].string
        model = v["model"].string
        provider = v["provider"].string
        let canonical = v["canonical_session"]
        let cid = canonical["resolved_id"].string.isEmpty ? canonical["id"].string : canonical["resolved_id"].string
        canonicalID = cid.isEmpty ? nil : cid
        preview = canonical["preview"].string
        skillCount = v["skill_count"].int
        pinned = meta["pinned"].bool; hidden = meta["hidden"].bool
    }
}

public struct Conversation: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var profile: String
    public var title: String
    public var preview: String
    public var updated: Date
    public var messageCount: Int?
    public var createdAt: Date?
    public init(_ v: JSONValue, profile: String) {
        id = v["resolved_id"].string.isEmpty ? v["id"].string : v["resolved_id"].string
        self.profile = profile
        title = v["title"].string
        if title.isEmpty { title = "New chat" }
        // The picker listing carries the latest reply. Older servers only send the first message.
        preview = v["last_reply"].string.isEmpty ? v["preview"].string : v["last_reply"].string
        let timestamp = max(v["last_active_at"].double, v["last_active"].double, v["last_activity_at"].double, v["started_at"].double)
        updated = Date(timeIntervalSince1970: timestamp)
        messageCount = v["message_count"].isNull ? nil : v["message_count"].int
        createdAt = v["started_at"].double > 0 ? Date(timeIntervalSince1970: v["started_at"].double) : nil
    }
}

public struct ChatMessage: Identifiable, Codable, Equatable, Sendable {
    /// `confirmed` means Hermes has the message. `uncertain` is being checked, `failed` was not received,
    /// and `waiting` was written offline for sending on the next connection.
    public enum Delivery: String, Codable, Sendable { case confirmed, sending, uncertain, failed, waiting }
    /// How a message written during a run was meant to reach it.
    public enum Intent: String, Codable, Sendable { case steer, queue }
    public var id: String
    public var role: String
    public var text: String
    public var delivery: Delivery
    public var streaming: Bool
    /// Chosen when Send is tapped and saved with the message. Hermes accepts one ID only once,
    /// so a retry with the same ID can never run the request twice.
    public var submissionID: String?
    public var intent: Intent?
    /// The exact text given to Hermes when it differs from the bubble (file references, commands).
    public var prompt: String?
    var attachments: [DraftAttachment]?
    public var createdAt: Date?
    /// Why Hermes did not take the message, shown under the bubble.
    public var problem: String?
    /// A reply cut off by a restart: Hermes has no copy, so the partial text stays here.
    public var interrupted: Bool
    /// A line from Hermes about the conversation, not a reply.
    public var isNotice: Bool
    public init(id: String = UUID().uuidString, role: String, text: String, delivery: Delivery = .confirmed, streaming: Bool = false,
                submissionID: String? = nil, intent: Intent? = nil, isNotice: Bool = false) {
        self.id = id; self.role = role; self.text = text; self.delivery = delivery; self.streaming = streaming
        self.submissionID = submissionID; self.intent = intent; self.isNotice = isNotice; interrupted = false
    }
    // Cached display data: a field added or dropped by a later build must never discard the chat.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? "assistant"
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        delivery = (try? c.decodeIfPresent(Delivery.self, forKey: .delivery)) ?? .confirmed
        streaming = try c.decodeIfPresent(Bool.self, forKey: .streaming) ?? false
        submissionID = try? c.decodeIfPresent(String.self, forKey: .submissionID)
        intent = try? c.decodeIfPresent(Intent.self, forKey: .intent)
        prompt = try? c.decodeIfPresent(String.self, forKey: .prompt)
        attachments = try? c.decodeIfPresent([DraftAttachment].self, forKey: .attachments)
        createdAt = try? c.decodeIfPresent(Date.self, forKey: .createdAt)
        problem = try? c.decodeIfPresent(String.self, forKey: .problem)
        interrupted = (try? c.decodeIfPresent(Bool.self, forKey: .interrupted)) ?? false
        isNotice = (try? c.decodeIfPresent(Bool.self, forKey: .isNotice)) ?? false
    }
    /// The text Hermes receives.
    public var wireText: String { prompt ?? text }
    /// A message written offline long ago may no longer be wanted: ask before sending it.
    public func needsConfirmation(at date: Date = Date()) -> Bool {
        delivery == .waiting && createdAt.map { date.timeIntervalSince($0) > 3600 } ?? true
    }
}

public struct ChatSnapshot: Codable, Sendable {
    public var storedID: String
    public var runtimeID: String
    public var profile: String
    public var title: String
    public var messages: [ChatMessage]
    public var lastSequence: Int
    public var epoch: String?
    public init(storedID: String, runtimeID: String = "", profile: String, title: String, messages: [ChatMessage] = [], lastSequence: Int = 0, epoch: String? = nil) {
        self.storedID = storedID; self.runtimeID = runtimeID; self.profile = profile; self.title = title
        self.messages = messages; self.lastSequence = lastSequence; self.epoch = epoch
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        storedID = try c.decode(String.self, forKey: .storedID)
        runtimeID = try c.decodeIfPresent(String.self, forKey: .runtimeID) ?? ""
        profile = try c.decodeIfPresent(String.self, forKey: .profile) ?? "default"
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Conversation"
        messages = (try? c.decodeIfPresent([ChatMessage].self, forKey: .messages)) ?? []
        lastSequence = try c.decodeIfPresent(Int.self, forKey: .lastSequence) ?? 0
        epoch = try c.decodeIfPresent(String.self, forKey: .epoch)
    }
}

public struct Routine: Identifiable, Sendable {
    public var id: String
    public var name: String
    public var prompt: String
    public var schedule: String
    public var rawSchedule: String
    public var nextRunAt: Date?
    public var paused: Bool
    public var completed: Bool
    public var scheduleSummary: String { RoutineSchedule(rawSchedule)?.summary ?? schedule }
    public init(_ v: JSONValue) {
        id = v["job_id"].string.isEmpty ? v["id"].string : v["job_id"].string
        name = v["name"].string.replacingOccurrences(of: #"^\[bot:[^\]]+\]\s*"#, with: "", options: .regularExpression)
        prompt = v["prompt"].string.isEmpty ? v["prompt_preview"].string : v["prompt"].string
        schedule = v["schedule_display"].string
        if schedule.isEmpty { schedule = v["schedule"].string }
        if schedule.isEmpty { schedule = v["schedule"]["display"].string }
        rawSchedule = RoutineSchedule.expression(from: v)
        if schedule.isEmpty { schedule = rawSchedule }
        nextRunAt = RoutineSchedule.nextRun(from: v)
        paused = v["paused"].bool || v["state"].string == "paused" || v["enabled"] == .bool(false)
        completed = v["state"].string == "completed"
    }
}
