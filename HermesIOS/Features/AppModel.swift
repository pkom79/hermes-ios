import Foundation
import Network
import Observation
@preconcurrency import UserNotifications
import WidgetKit
import UIKit
import ImageIO

struct CachedWorkspace: Codable, Sendable {
    var profiles: [AgentProfile] = []
    var sessions: [Conversation] = []
    var historyIndex: ConversationIndex?
    /// Loaded chats only. Each chat lives in its own file (`LocalCache.chatKey`), written when it changes.
    var chats: [String: ChatSnapshot] = [:]
    /// Every cached chat key with its last use; the oldest beyond `chatLimit` are pruned.
    var chatIndex: [String: Date] = [:]
    var drafts: [String: String] = [:]
    var selected: String?
    var attachments: [String: [DraftAttachment]]?
    var imageCleanup: [String: [String]]?
    var activity: ConversationActivity?
    var botConversations: [String: Conversation]?
    /// The agent on screen, also when no chat is open.
    var profile: String?
    var sides: SideChats?
    /// Chats with messages written offline for the next connection.
    var waiting: Set<String>?
    /// True when an older single-file cache carried its chats inline: they are rewritten as chat files.
    var migratedChats = false
    static let chatLimit = 30

    private enum CodingKeys: String, CodingKey {
        case profiles, sessions, historyIndex, chats, chatIndex, drafts, selected, attachments, imageCleanup, activity, botConversations, profile, sides, waiting
    }
    init() {}
    // Display cache: a field that no longer decodes costs that field, never the whole workspace.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        profiles = (try? c.decodeIfPresent([AgentProfile].self, forKey: .profiles)) ?? []
        sessions = (try? c.decodeIfPresent([Conversation].self, forKey: .sessions)) ?? []
        historyIndex = try? c.decodeIfPresent(ConversationIndex.self, forKey: .historyIndex)
        chats = (try? c.decodeIfPresent([String: ChatSnapshot].self, forKey: .chats)) ?? [:]
        chatIndex = (try? c.decodeIfPresent([String: Date].self, forKey: .chatIndex)) ?? [:]
        drafts = (try? c.decodeIfPresent([String: String].self, forKey: .drafts)) ?? [:]
        selected = try? c.decodeIfPresent(String.self, forKey: .selected)
        attachments = try? c.decodeIfPresent([String: [DraftAttachment]].self, forKey: .attachments)
        imageCleanup = try? c.decodeIfPresent([String: [String]].self, forKey: .imageCleanup)
        activity = try? c.decodeIfPresent(ConversationActivity.self, forKey: .activity)
        botConversations = try? c.decodeIfPresent([String: Conversation].self, forKey: .botConversations)
        profile = try? c.decodeIfPresent(String.self, forKey: .profile)
        sides = try? c.decodeIfPresent(SideChats.self, forKey: .sides)
        waiting = try? c.decodeIfPresent(Set<String>.self, forKey: .waiting)
        if !chats.isEmpty {
            migratedChats = true
            for key in chats.keys where chatIndex[key] == nil { chatIndex[key] = .distantPast }
        }
    }
    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(profiles, forKey: .profiles); try c.encode(sessions, forKey: .sessions)
        try c.encodeIfPresent(historyIndex, forKey: .historyIndex); try c.encode(chatIndex, forKey: .chatIndex)
        try c.encode(drafts, forKey: .drafts); try c.encodeIfPresent(selected, forKey: .selected)
        try c.encodeIfPresent(attachments, forKey: .attachments); try c.encodeIfPresent(imageCleanup, forKey: .imageCleanup)
        try c.encodeIfPresent(activity, forKey: .activity); try c.encodeIfPresent(botConversations, forKey: .botConversations)
        try c.encodeIfPresent(profile, forKey: .profile); try c.encodeIfPresent(sides, forKey: .sides); try c.encodeIfPresent(waiting, forKey: .waiting)
    }
}

/// Hermes said no before taking the message. The bubble already says why.
struct RefusedMessage: Error {}

@MainActor @Observable
final class AppModel {
    enum ConnectionState { case offline, connecting, connected, signInRequired }
    var connections: [SavedConnection] = []
    var activeConnection: SavedConnection?
    var state: ConnectionState = .offline {
        didSet {
            if state == .connected, oldValue != .connected { presence.reset(); problem = nil }
            if state != .connected { quiet = false }
            refreshPresence(); updateStatus()
        }
    }
    /// Why Hermes is unreachable, once an attempt has failed.
    var problem: ConnectionProblem? { didSet { updateStatus() } }
    /// Hermes has left something unanswered for five seconds.
    var quiet = false { didSet { if quiet != oldValue { updateStatus() } } }
    /// What the interface shows. Interruptions of a couple of seconds never reach it.
    private(set) var status = ConnectionStatus.connected
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    /// The connection whose session ended, while its sign-in form is open.
    var signInRequest: SavedConnection?
    var profiles: [AgentProfile] = []
    var botConversations: [String: Conversation] = [:]
    var sessions: [Conversation] = []
    var historyRevision = 0
    @ObservationIgnored private let historyRequests = HistoryRequests()
    @ObservationIgnored var historyIndex = ConversationIndex()
    var profile = "default" {
        didSet { if !demo, oldValue != profile { sessions = historyIndex[profile]; routines = [] } }
    }
    var selected: ChatSnapshot? {
        didSet {
            guard oldValue?.storedID != selected?.storedID || oldValue?.profile != selected?.profile else { return }
            refreshPresence()
        }
    }
    var transcript = Transcript() {
        // No `oldValue`: copying the transcript on every streamed token would be costly.
        didSet {
            let running = transcript.running
            if running != lastTurnRunning { lastTurnRunning = running; turnRunningChanged(running) }
            let state: AgentBoard.State? = transcript.approval != nil || transcript.clarification != nil || transcript.credential != nil ? .needsYou : running ? .working : nil
            if state != lastBoardState {
                lastBoardState = state; observeOpenChat(state)
                if let state { LiveActivities.shared.updateReply(waiting: state == .needsYou) }
            }
            if stopRequested { continueStop() }
        }
    }
    @ObservationIgnored private var lastTurnRunning = false
    @ObservationIgnored var lastBoardState: AgentBoard.State?
    /// What every agent is doing. Read while the app is open, never in the background.
    var board = AgentBoard()
    @ObservationIgnored var boardTask: Task<Void, Never>?
    @ObservationIgnored var listsReadAt = Date.distantPast
    /// The agent whose chat is being opened, for progress on its row.
    var openingProfile: String?
    @ObservationIgnored var latestPick = UUID()
    /// Stop was tapped and Hermes has not confirmed it yet.
    var stopping = false
    @ObservationIgnored var stopRequested = false
    var sides = SideChats()
    /// Latest conversations of each agent, for the board.
    var recent: [String: [Conversation]] = [:]
    var workspaceDrafts: [String: String] {
        get { access(keyPath: \.workspaceDrafts); return workspace.drafts }
        set { withMutation(keyPath: \.workspaceDrafts) { workspace.drafts = newValue } }
    }
    /// False once a server refused the richer listing.
    @ObservationIgnored var listsPreviews = true
    var draft = ""
    var attachmentDrafts: [String: [DraftAttachment]] = [:]
    var attachments: [DraftAttachment] { attachmentDrafts[draftKey] ?? [] }
    /// A voice call keeps running like a phone call: screen locked or app in the background,
    /// the socket and audio stay up (UIBackgroundModes `audio`) until the call ends.
    var voiceActive = false {
        didSet {
            if oldValue && !voiceActive && !foreground && !sending { suspendConnection() }
            refreshPresence()
            if voiceActive != oldValue { voiceActive ? startCallActivity() : LiveActivities.shared.endCall() }
        }
    }
    var importingAttachments = false
    @ObservationIgnored var imageCleanup: [String: [String]] = [:]
    var navigationRevision = UUID()
    var notice: String?
    var chatError: String?
    var toast: String?
    var conversationActivity = ConversationActivity()
    @ObservationIgnored private var chatVisible = true
    private var ownershipConflictContext: String?
    var canContinueInNewChat: Bool { notice == RPCFailure.ownershipMessage && ownershipConflictContext == attachmentContext && !sending && !voiceActive }
    var commandOutput: String?
    var routines: [Routine] = []
    var botMode = true
    var opening = false
    var sending = false
    var demo = false
    var hasBooted = false
    /// True until the saved connections are read: no onboarding flash on a cold start.
    var booting = true
    var notificationRoutingReady = false
    var hasBotProtocol = false
    var draftKey: String { selected.map { key($0.profile, $0.storedID) } ?? "draft-\(profile)" }
    var agent: AgentProfile? { profiles.first { $0.name == (selected?.profile ?? profile) } }
    var canSend: Bool { (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) && !importingAttachments && !voiceActive && (state == .connected || demo) && !opening && !sending && !transcript.running && transcript.lost == nil && openingProfile == nil && (selected == nil || !(selected?.runtimeID.isEmpty ?? true) || demo) }

    /// Push channel for spoken replies, fed straight from the socket (before UI batching).
    /// Only events of the selected runtime are delivered; the voice session owns the subscription.
    enum SpeechEvent: Sendable {
        case delta(runtime: String, text: String)
        /// The turn ended: `text` is Hermes' final answer, `status` its native completion status.
        case complete(runtime: String, text: String, status: String)
    }
    @ObservationIgnored var speechSink: ((SpeechEvent) -> Void)?

    /// Display warm-start only (each tool reloads from Hermes); bounded so it can't grow per screen visited.
    @ObservationIgnored var toolCache: [String: JSONValue] = [:] {
        didSet { if toolCache.count > 60 { toolCache = [:] } }
    }
    @ObservationIgnored let cache = LocalCache()
    @ObservationIgnored private var dirtyChats = Set<String>()
    @ObservationIgnored private var chatFingerprints: [String: Int] = [:]
    @ObservationIgnored private var saveAgain: Duration?
    @ObservationIgnored private var heldOverflow = false
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var pathSignature: String?
    @ObservationIgnored private var online = true
    @ObservationIgnored private var reconnectWaiting = false
    /// Methods whose contract has no `profile` param: the dispatcher rejects unknown keys (4000).
    private static let profilelessMethods: Set<String> = [
        "browser.controller.detach", "browser.controller.heartbeat", "browser.controller.register", "browser.controller.result",
        "client.capabilities", "diagnostics.share_nous", "gateway.capabilities", "image.generate", "learning.delete",
        "learning.detail", "learning.edit", "learning.frames", "model.disconnect", "model.save_key",
        "onboarding.ensure_setup_profile", "onboarding.ensure_setup_session", "onboarding.mark_seen",
        "onboarding.record_failed_start", "onboarding.reset_setup_profile", "onboarding.state", "paste.collapse", "ping",
        "plugins.list", "reload.env", "reload.mcp", "tools.list", "tools.show", "toolsets.list"
    ]
    @ObservationIgnored var http: HermesHTTP?
    @ObservationIgnored var socket: HermesSocket?
    @ObservationIgnored var workspace = CachedWorkspace()
    private(set) var avatars: [String: UIImage] = [:]
    @ObservationIgnored private var avatarTask: Task<Void, Never>?
    @ObservationIgnored private var avatarRevision = UUID()
    @ObservationIgnored private var avatarRequest: (socket: HermesSocket, names: Set<String>)?
    @ObservationIgnored private var avatarsChanged = false
    @ObservationIgnored private var avatarData: [String: Data] = [:]
    @ObservationIgnored private var loadedAvatars: Set<String> = []

    private func resetAvatars() {
        avatarTask?.cancel()
        avatarTask = nil
        avatarRequest = nil
        avatarsChanged = false
        avatarRevision = UUID()
        loadedAvatars = []
        avatarData = [:]
        avatars = [:]
    }

    // Downsample off the UI thread to the largest avatar size at 3x.
    nonisolated private static func thumbnail(_ asset: JSONValue) -> Data? {
        guard let bytes = AgentProfile.avatarBytes(asset),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                      kCGImageSourceCreateThumbnailWithTransform: true,
                                      kCGImageSourceThumbnailMaxPixelSize: 156]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image).pngData()
    }

    func reloadAvatars() async {
        guard !demo, state == .connected else { return }
        avatarRequest = nil
        loadedAvatars.removeAll()
        do { try await refreshProfiles(); await avatarTask?.value }
        catch { if !Task.isCancelled { toast = "Could not refresh agents." } }
    }

    private func syncAvatars() {
        guard let socket, let id = activeConnection?.id, !demo else { return }
        let names = profiles.filter { $0.hasAvatar == true }.map(\.name)
        let wanted = Set(names)
        if avatarRequest?.socket === socket, avatarRequest?.names == wanted { return }
        avatarTask?.cancel()
        avatarRequest = nil
        let removed = Set(avatarData.keys).subtracting(wanted)
        if !removed.isEmpty { avatarsChanged = true }
        for name in removed { avatars[name] = nil; avatarData[name] = nil }
        loadedAvatars.formIntersection(wanted)
        guard avatarsChanged || !wanted.isSubset(of: loadedAvatars) else { return }
        avatarRequest = (socket, wanted)
        let revision = UUID()
        avatarRevision = revision
        let key = id.uuidString + "-avatars"
        avatarTask = Task { [weak self] in
            guard let self else { return }
            // Serialize image requests so large source files never flood the chat socket.
            defer { if avatarRevision == revision { avatarRequest = nil } }
            for name in names where !loadedAvatars.contains(name) {
                guard !Task.isCancelled, self.socket === socket, avatarRevision == revision else { return }
                do {
                    let result = try await socket.call("profiles.get_asset", ["name": .string(name), "asset": "avatar"])
                    let bytes = await Task.detached(priority: .utility) { Self.thumbnail(result) }.value
                    guard !Task.isCancelled, self.socket === socket, avatarRevision == revision else { return }
                    if let bytes, let image = UIImage(data: bytes) {
                        if avatarData[name] != bytes {
                            avatars[name] = image
                            avatarData[name] = bytes
                            avatarsChanged = true
                        }
                        loadedAvatars.insert(name)
                    } else if case .bool(false) = result["found"] {
                        avatars[name] = nil
                        avatarData[name] = nil
                        avatarsChanged = true
                    }
                } catch { if Task.isCancelled || self.socket !== socket { return } }
            }
            if avatarsChanged, avatarRevision == revision {
                do {
                    try await cache.save(avatarData, key: key)
                    if avatarRevision == revision { avatarsChanged = false }
                } catch { /* Keep the images in memory and retry on the next roster update. */ }
            }
        }
    }
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// When the waiting save runs. Nil while it is writing.
    @ObservationIgnored private var saveDue: ContinuousClock.Instant?
    @ObservationIgnored private var suspendTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var held = ReplayBuffer()
    @ObservationIgnored private var buffering = false
    @ObservationIgnored private var streamEvents: [JSONValue] = []
    @ObservationIgnored var selectionGeneration = UUID()
    @ObservationIgnored var hydratedSelection: UUID?
    @ObservationIgnored var connectionGeneration = UUID()
    @ObservationIgnored var foreground = true
    @ObservationIgnored private lazy var presence = PresenceBeacon(client: { [weak self] in self?.http },
                                                                    installationID: { PushNotifications.shared.installationID })
    // MARK: Live Activities

    private func startCallActivity() {
        guard !demo else { return }
        LiveActivities.shared.endReply(quiet: true)
        LiveActivities.shared.startCall(title: agent?.title ?? "Hermes", profile: selected?.profile ?? profile, phase: "listening", muted: false)
    }

    /// A reply in progress gets a Lock Screen/Dynamic Island activity only when the user leaves the app: while the app
    /// is in front it would be noise, and starting an activity costs a call on the main thread plus two requests.
    /// ActivityKit only starts one while the app is still in front, so this runs when the scene goes inactive.
    func appBecameInactive() {
        guard !demo, transcript.running, !voiceActive, state == .connected else { return }
        LiveActivities.shared.register = { [weak self] token, id, started in await self?.registerActivity(token: token, id: id, started: started) }
        LiveActivities.shared.unregister = { [weak self] id in await self?.unregisterActivity(id: id) }
        LiveActivities.shared.startReply(title: agent?.title ?? "Hermes", profile: selected?.profile ?? profile, waiting: lastBoardState == .needsYou)
    }

    private func turnRunningChanged(_ running: Bool) {
        if !running { stopping = false; stopRequested = false }
        guard !demo else { return }
        if !running {
            LiveActivities.shared.finishReply(foreground: foreground)
            if foreground, !voiceActive, transcript.failure == nil { Haptics.done() }
        }
    }

    private func registerActivity(token: String, id: String, started: Double) async {
        guard !demo, let http, let connection = activeConnection, let selected, PushNotifications.shared.enabled.contains(connection.id) else { return }
        let body: JSONValue = .object(["installation_id": .string(PushNotifications.shared.installationID), "connection_id": .string(connection.id.uuidString),
                                       "profile": .string(selected.profile), "session_id": .string(selected.storedID), "activity_id": .string(id),
                                       "token": .string(token), "environment": .string(PushNotifications.apnsEnvironment), "kind": .string("reply"),
                                       "started_at": .number(started)])
        _ = try? await http.request("/api/plugins/hermes-ios-push/activities", method: "PUT", body: body)
    }

    private func unregisterActivity(id: String) async {
        guard !demo, let http else { return }
        _ = try? await http.request("/api/plugins/hermes-ios-push/activities/\(PushNotifications.shared.installationID)/\(id)", method: "DELETE")
    }

    /// Set by `hermesios://voice` (widget); the chat opens the voice sheet, also after a cold launch.
    var pendingVoiceLaunch = false
    var showAgentsOnLaunch = false
    @ObservationIgnored private var widgetRefreshedAt = Date.distantPast
    @ObservationIgnored private var widgetUnavailable = false
    /// What the Share sheet, Siri and Shortcuts were last told.
    @ObservationIgnored var publishedAgents: AgentDirectory?

    /// `hermesios://voice` opens a call; any other widget link just opens the app.
    func handle(url: URL) {
        guard url.scheme == "hermesios" else { return }
        if url.host == "voice" { pendingVoiceLaunch = true }
    }

    /// Saves the Noriven snapshot for the widgets and asks WidgetKit to redraw. Best effort and quiet:
    /// a server without the plugin (404) or without access is remembered until the next connection.
    func refreshWidgets(retryUnavailable: Bool = false) async {
        if retryUnavailable { widgetUnavailable = false }      // a new connection retries a plugin installed meanwhile
        guard !demo, !widgetUnavailable, let http, Date.now.timeIntervalSince(widgetRefreshedAt) > 15 * 60 else { return }
        widgetRefreshedAt = .now
        if await WidgetRefresh.run(using: http) == .unavailable { widgetUnavailable = true }
    }

    /// The connection is wanted while the app is visible or a voice call is running.
    var connectionWanted: Bool { foreground || voiceActive }

    func boot() async {
        guard !hasBooted else { return }
        hasBooted = true
        defer { notificationRoutingReady = true; booting = false }
        PushNotifications.shared.suppressesPresentation = { [weak self] envelope in self?.suppressesBanner(for: envelope) ?? false }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--demo") { loadDemo(); return }
        #endif
        startPathMonitor()
        LiveActivities.shared.endOrphans()
        ActivityActions.handler = { [weak self] action in
            switch action {
            case .toggleMute: VoiceCallRemote.current?.toggleMicrophone()
            case .endCall: VoiceCallRemote.current?.pause()
            case .stopReply: Task { [weak self] in await self?.interrupt() }
            }
        }
        connections = await cache.read([SavedConnection].self, key: "connections") ?? []
        if let first = connections.first {
            let opening = OpeningScreen.resolve(UserDefaults.standard.string(forKey: OpeningScreen.preference),
                                                hasTarget: pendingVoiceLaunch || PushNotifications.shared.pendingTarget != nil)
            await activate(first, opening: opening)
            showAgentsOnLaunch = opening == .agents && !pendingVoiceLaunch && PushNotifications.shared.pendingTarget == nil
        }
    }

    /// Wi-Fi/cellular switches and returning coverage reconnect at once instead of waiting
    /// for the heartbeat (up to ~60 s) or the exponential backoff.
    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let usable = path.status == .satisfied
            let signature = path.availableInterfaces.map { "\($0.type)-\($0.name)" }.joined(separator: ",")
            Task { @MainActor [weak self] in self?.networkChanged(usable: usable, signature: signature) }
        }
        monitor.start(queue: DispatchQueue(label: "org.hermesios.path", qos: .utility))
        pathMonitor = monitor
    }

    private func networkChanged(usable: Bool, signature: String) {
        let previous = pathSignature
        pathSignature = usable ? signature : nil
        online = usable
        guard usable, connectionWanted, !demo, http != nil, state != .signInRequired else { return }
        if state == .connected {
            // Same network, or a change while a send awaits its receipt: leave the channel alone.
            guard let previous, previous != signature, !sending, let socket else { return }
            Task { [weak self] in
                guard await !socket.probe(), let self, self.socket === socket else { return }
                socket.close(); self.disconnected(RPCFailure("The network has changed.", code: -1))
            }
        } else if (previous == nil || previous != signature) && (reconnectTask == nil || reconnectWaiting) {
            // A usable path appeared: retry now rather than sleeping out the backoff.
            reconnectTask?.cancel(); reconnectTask = nil; reconnectWaiting = false
            socket?.close()
            startReconnect()
        }
    }

    func openNotification(_ target: NotificationTarget) async {
        // Notification taps can precede boot, or arrive during an in-flight upload.
        // Keep the target durable until it can be selected without losing a draft.
        while !notificationRoutingReady || sending || voiceActive {
            if notificationRoutingReady && connections.isEmpty {
                notice = "This alert is from a server that isn’t set up on this iPhone."
                PushNotifications.shared.opened(target)
                return
            }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
        guard !Task.isCancelled, PushNotifications.shared.pendingTarget == target else { return }
        guard let connection = connections.first(where: { $0.id == target.connectionID }) else {
            notice = "This alert is from a server that isn’t set up on this iPhone anymore."
            PushNotifications.shared.opened(target); return
        }
        if activeConnection?.id != connection.id { await activate(connection) }
        guard !Task.isCancelled, PushNotifications.shared.pendingTarget == target else { return }
        showAgentsOnLaunch = false
        navigationRevision = UUID()
        let row: JSONValue = ["id": .string(target.sessionID), "title": "Conversation"]
        await openConversation(Conversation(row, profile: target.profile))
        if !Task.isCancelled { PushNotifications.shared.opened(target) }
    }

    func addConnection(_ connection: SavedConnection, username: String, password: String, token: String) async throws {
        let client = HermesHTTP(connection)
        do {
            let status = try await client.request("/api/status")
            if connection.mode == "token" { try client.useToken(token) }
            else {
                if status["auth_providers"].array.isEmpty && !status["auth_required"].bool {
                    throw RPCFailure("Turn on password sign-in on your Hermes server first. The setup guide shows how.")
                }
                try await client.signIn(username: username, password: password)
            }
            let probe = HermesSocket()
            try await probe.open(http: client)
            let result = try await probe.call("profiles.list")
            guard !result["profiles"].array.isEmpty else { probe.close(); throw RPCFailure("This server has no agents.") }
            probe.close(); client.invalidate()
            var connection = connection
            if connection.mode != "token" { connection.username = username }
            connections.removeAll { $0.id == connection.id }
            connections.insert(connection, at: 0)
            try await cache.save(connections, key: "connections")
            await activate(connection)
        } catch {
            client.invalidate()
            if !connections.contains(where: { $0.id == connection.id }) { Keychain.delete(connection.id.uuidString) }
            throw error
        }
    }

    func activate(_ connection: SavedConnection, opening launchScreen: OpeningScreen = .lastChat) async {
        saveTask?.cancel(); saveTask = nil
        await persistNow()
        reconnectTask?.cancel(); reconnectTask = nil
        refreshTask?.cancel(); streamTask?.cancel()
        socket?.close(); http?.invalidate()
        toolCache = [:]; dirtyChats = []; chatFingerprints = [:]
        connectionGeneration = UUID(); selectionGeneration = UUID()
        let generation = connectionGeneration
        resetAvatars()
        activeConnection = connection; demo = false; state = .connecting; routines = []
        let ordered = [connection] + connections.filter { $0.id != connection.id }
        if ordered != connections { connections = ordered; try? await cache.save(connections, key: "connections") }
        guard generation == connectionGeneration else { return }
        opening = false; sending = false; buffering = false; held = ReplayBuffer(); streamEvents = []
        let restored = await cache.read(CachedWorkspace.self, key: connection.id.uuidString) ?? CachedWorkspace()
        guard generation == connectionGeneration else { return }
        let images = await cache.read([String: Data].self, key: connection.id.uuidString + "-avatars") ?? [:]
        guard generation == connectionGeneration else { return }
        avatarData = images
        avatars = images.compactMapValues { UIImage(data: $0) }
        workspace = restored
        if restored.migratedChats { dirtyChats = Set(restored.chats.keys) }
        conversationActivity = restored.activity ?? ConversationActivity()
        chatError = nil; toast = nil
        attachmentDrafts = restored.attachments ?? [:]
        imageCleanup = restored.imageCleanup ?? [:]
        profiles = workspace.profiles
        botConversations = workspace.botConversations ?? [:]
        historyIndex = workspace.historyIndex ?? ConversationIndex(legacy: workspace.sessions)
        let restoredChat = await loadChat(workspace.selected)
        guard generation == connectionGeneration else { return }
        selected = launchScreen == .workspace ? nil : restoredChat
        // The agent chosen last, even when it was left on a new chat. A removed agent is reported by `refreshProfiles`.
        profile = restoredChat?.profile ?? workspace.profile ?? profiles.first?.name ?? "default"
        sides = restored.sides ?? SideChats(); sides.connectionLost()
        board = AgentBoard(); recent = [:]; listsPreviews = true; problem = nil; openingProfile = nil; stopping = false; stopRequested = false
        sessions = historyIndex[profile]
        transcript = Transcript(messages: selected?.messages ?? [], lastSequence: selected?.lastSequence ?? 0)
        draft = workspace.drafts[draftKey] ?? ""
        conversationActivity.visit(profile: profile)
        http = HermesHTTP(connection)
        startReconnect()
    }

    /// Skips the pause between two attempts. After a sign-in error only new credentials help.
    func reconnectNow() {
        guard state != .connected, state != .signInRequired, reconnectTask == nil || reconnectWaiting else { return }
        reconnectTask?.cancel(); reconnectTask = nil; reconnectWaiting = false
        socket?.close()
        startReconnect()
    }

    func startReconnect() {
        guard connectionWanted, !demo, http != nil, reconnectTask == nil else { return }
        let generation = connectionGeneration
        reconnectTask = Task { [weak self] in
            var attempt = 0
            while let self, !Task.isCancelled, generation == self.connectionGeneration, self.connectionWanted {
                if self.state != .connecting { self.state = .connecting }
                do {
                    guard let http = self.http else { return }
                    let channel = HermesSocket()
                    self.socket = channel
                    channel.onEvent = { [weak self, weak channel] event in
                        guard let self, let channel, self.socket === channel, generation == self.connectionGeneration else { return }
                        self.receive(event)
                    }
                    channel.onRequestsChanged = { [weak self, weak channel] in
                        guard let self, let channel, self.socket === channel, generation == self.connectionGeneration else { return }
                        self.syncServerRequests()
                    }
                    channel.onQuiet = { [weak self, weak channel] quiet in
                        guard let self, let channel, self.socket === channel, generation == self.connectionGeneration else { return }
                        self.quiet = quiet
                    }
                    channel.isBusy = { [weak self] in self?.transcript.running == true || self?.sending == true }
                    channel.onDisconnect = { [weak self, weak channel] error in
                        guard let self, let channel, self.socket === channel, generation == self.connectionGeneration else { return }
                        self.disconnected(error)
                    }
                    self.buffering = true; self.held = ReplayBuffer()
                    try await channel.open(http: http)
                    try Task.checkCancellation()
                    guard generation == self.connectionGeneration else { return }
                    // An agent opened offline before its first chat has nothing to resume yet.
                    while let selected = self.selected, !selected.storedID.isEmpty {
                        let selection = self.selectionGeneration
                        do { try await self.attach(selected, generation: selection) }
                        catch is CancellationError {
                            try Task.checkCancellation()
                            guard generation == self.connectionGeneration else { return }
                            if selection != self.selectionGeneration { continue }
                            throw CancellationError()
                        } catch let error as RPCFailure where error.code > 0 && error.code != 401 && !error.retryableSessionResume {
                            if selection == self.selectionGeneration {
                                self.selected?.runtimeID = ""; self.notice = error.localizedDescription
                            }
                        }
                        if selection == self.selectionGeneration { break }
                    }
                    self.buffering = false
                    guard generation == self.connectionGeneration, !Task.isCancelled else { return }
                    self.state = .connected
                    self.reconnectTask = nil
                    self.scheduleListRefresh(delay: 0)
                    self.connectionReady()
                    return
                } catch {
                    guard !Task.isCancelled, generation == self.connectionGeneration else { return }
                    self.socket?.close()
                    let problem = ConnectionProblem.classify(error, online: self.online)
                    self.problem = problem
                    if problem == .signIn {
                        self.state = .signInRequired; self.notice = error.localizedDescription
                        self.reconnectTask = nil; return
                    }
                    attempt += 1
                    if attempt >= 2 { self.state = .offline }
                    self.reconnectWaiting = true
                    defer { self.reconnectWaiting = false }
                    do { try await Task.sleep(for: .seconds(problem.pause(attempt: attempt) + Double.random(in: 0...0.4))) }
                    catch { return }
                }
            }
        }
    }

    private func disconnected(_ error: Error) {
        flushStream()
        state = .offline; opening = false
        sides.connectionLost(); stopping = false; stopRequested = false
        for i in transcript.messages.indices where transcript.messages[i].delivery == .sending { transcript.messages[i].delivery = .uncertain }
        scheduleSave()
        startReconnect()
    }

    func setForeground(_ active: Bool) async {
        foreground = active
        refreshPresence()
        if active {
            clearDeliveredForSelected()
            if state != .connected, !sending { startReconnect() }
            suspendTask?.cancel(); suspendTask = nil
            refreshBoardSoon()
            LiveActivities.shared.endReply(quiet: true)
        } else {
            let lease = BackgroundLease(name: "Save chat")
            defer { lease.end() }
            await persistNow()
            // Keep the channel until an in-flight submission is acknowledged, and for a voice call. Otherwise a short
            // grace period: leaving the app for a few seconds must not cost a full reconnect on return.
            if !sending && !voiceActive {
                let hold = BackgroundLease(name: "Hermes socket grace")
                suspendTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(20))
                    if let self, !Task.isCancelled, !self.foreground, !self.sending, !self.voiceActive { self.suspendConnection() }
                    hold.end()
                }
            }
        }
    }

    func suspendConnection() {
        reconnectTask?.cancel(); reconnectTask = nil
        refreshTask?.cancel(); refreshTask = nil
        flushStream()
        socket?.close(); state = .offline
        sides.connectionLost(); stopping = false; stopRequested = false
    }

    /// Shows a problem only when it lasts. Good news, and anything that needs an action, shows at once.
    private func updateStatus() {
        let next: ConnectionStatus = switch state {
        case .connected: quiet ? .checking : .connected
        case .signInRequired: .problem(.signIn)
        case .connecting, .offline: problem.map(ConnectionStatus.problem) ?? .connecting
        }
        statusTask?.cancel(); statusTask = nil
        guard next != status else { return }
        if status != .connected || next == .problem(.signIn) || next == .checking { status = next; return }
        statusTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            guard let self else { return }
            self.statusTask = nil
            self.status = next
        }
    }

    private func scheduleListRefresh(delay: Double = 0.7) {
        guard foreground, state == .connected else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            // Independent reads: a slow roster must never block the chat or history.
            async let roster: Void = self.refreshProfiles()
            do { try await self.refreshSessions() } catch { }
            do { try await roster } catch { }
        }
    }

    func refreshProfiles() async throws {
        guard let socket else { return }
        let generation = connectionGeneration
        let result = try await socket.call("profiles.list", ["include_sessions": true])
        try Task.checkCancellation()
        guard generation == connectionGeneration, self.socket === socket else { return }
        guard case .array = result["profiles"] else { throw RPCFailure("Hermes sent an agent list this app can’t read.") }
        profiles = result["profiles"].array.map(AgentProfile.init)
        syncAvatars()
        let canonical = result["profiles"].array.compactMap { row -> Conversation? in
            let session = row["canonical_session"]
            guard !session["id"].string.isEmpty else { return nil }
            return Conversation(session, profile: row["name"].string)
        }
        botConversations = Dictionary(canonical.map { ($0.profile, $0) }, uniquingKeysWith: { _, latest in latest })
        observeConversations(canonical, establishesBaseline: false)
        hasBotProtocol = result["bot_mode_protocol"].bool
        board.keep(Set(profiles.map(\.name)))
        if selected == nil, !profiles.contains(where: { $0.name == profile }), let first = profiles.first {
            let missing = profile
            saveCurrent()
            profile = first.name; draft = workspace.drafts[draftKey] ?? ""
            if missing != "default" { notice = "“\(missing)” is no longer on this server. You’re now with \(first.title)." }
        }
        scheduleSave()
    }

    func refreshSessions() async throws {
        guard !demo else { return }
        guard state == .connected, let socket else { throw RPCFailure("Connecting to Hermes…", code: -1) }
        let generation = connectionGeneration
        let owner = profile
        let scope = "\(ObjectIdentifier(socket))|\(owner)"
        let result = try await historyRequests.load(scope: scope) { try await self.sessionList(owner, limit: 100, on: socket) }
        try Task.checkCancellation()
        guard generation == connectionGeneration, self.socket === socket, state == .connected else { throw CancellationError() }
        guard case .array = result["sessions"] else { throw RPCFailure("Hermes sent a chat list this app can’t read.") }
        let rows = result["sessions"].array.map { Conversation($0, profile: owner) }
        observeConversations(rows, baselineProfile: owner)
        historyIndex.update(rows, profile: owner)
        if profile == owner { sessions = historyIndex[owner]; historyRevision += 1 }
        scheduleSave()
    }

    func changeProfile(_ name: String) async {
        guard !sending, !voiceActive, name != profile else { return }
        saveCurrent()
        selectionGeneration = UUID(); buffering = false; held = ReplayBuffer(); opening = false
        selected = nil; transcript = Transcript(); profile = name
        chatError = nil; conversationActivity.visit(profile: name)
        draft = workspace.drafts[draftKey] ?? ""
        do { try await refreshSessions() } catch { notice = error.localizedDescription }
    }

    func openConversation(_ conversation: Conversation, title: String? = nil) async {
        guard !sending, !voiceActive else { return }
        latestPick = UUID(); openingProfile = nil
        do { try await show(conversation, title: title) }
        catch { if foreground, !(error is CancellationError) { notice = error.localizedDescription } }
    }

    /// Puts a conversation on screen from its saved copy, then connects it. Throws only for the conversation still on screen.
    func show(_ conversation: Conversation, title: String? = nil) async throws {
        let pick = latestPick
        let cached = demo ? workspace.chats[key(conversation.profile, conversation.id)] : await loadChat(key(conversation.profile, conversation.id))
        guard !sending, !voiceActive, pick == latestPick else { return }
        // Words typed before an agent's first chat existed follow it into that chat.
        let carried = selected?.storedID.isEmpty == true && selected?.profile == conversation.profile ? draft : ""
        saveCurrent()
        let generation = UUID(); selectionGeneration = generation
        selected = cached ?? ChatSnapshot(storedID: conversation.id, profile: conversation.profile, title: title ?? conversation.title)
        if let title { selected?.title = title }
        profile = conversation.profile
        chatError = nil; conversationActivity.visit(profile: conversation.profile)
        transcript = Transcript(messages: selected?.messages ?? [], lastSequence: selected?.lastSequence ?? 0)
        draft = workspace.drafts[draftKey] ?? ""
        if draft.isEmpty { draft = carried }
        opening = true
        defer { if generation == selectionGeneration { opening = false; markCurrentConversationRead(); clearDeliveredForSelected() } }
        guard !demo, state == .connected, let selected else { return }
        do { try await attach(selected, generation: generation) }
        catch {
            if generation == selectionGeneration { self.selected?.runtimeID = ""; hydratedSelection = nil; throw error }
        }
    }

    func attach(_ chat: ChatSnapshot, generation: UUID) async throws {
        guard let socket else { return }
        let connection = connectionGeneration
        func validate() throws {
            try Task.checkCancellation()
            guard generation == selectionGeneration, connection == connectionGeneration, self.socket === socket else { throw CancellationError() }
        }
        buffering = true; held = ReplayBuffer(); heldOverflow = false
        defer { if generation == selectionGeneration { buffering = false } }
        // The selected chat's transcript carries the authoritative replay watermark.
        let sequence = transcript.lastSequence
        let unsettled = transcript.messages.filter { $0.attachments != nil && $0.delivery != .confirmed }.map(\.id)
        let canReplay = !chat.runtimeID.isEmpty && chat.epoch == socket.epoch && sequence > 0 && !transcript.messages.contains(where: { [.sending, .uncertain].contains($0.delivery) || ($0.intent == .steer && $0.delivery == .confirmed) })
        let response = try await socket.call("session.resume", ["close_on_disconnect": false, "profile": .string(chat.profile), "session_id": .string(chat.storedID), "omit_messages": .bool(canReplay)])
        try validate()
        let runtime = response["session_id"].string
        guard !runtime.isEmpty else { throw RPCFailure("Hermes didn’t open this chat.") }
        selected?.runtimeID = runtime
        let stored = response["session_key"].string.isEmpty ? response["stored_session_id"].string : response["session_key"].string
        if !stored.isEmpty { selected?.storedID = stored }
        selected?.epoch = socket.epoch
        let replay = try await socket.call("session.events.since", ["session_id": .string(runtime), "last_seen": .number(Double(canReplay && runtime == chat.runtimeID ? sequence : 0))], sessionProfile: chat.profile, timeout: 40)
        try validate()
        if canReplay && runtime == chat.runtimeID && !replay["truncated"].bool && !heldOverflow && replay["epoch"].string == socket.epoch {
            let events = held.drain(replayed: replay["events"].array, after: transcript.lastSequence, session: runtime)
            transcript.restoreControls(response)
            for event in events { transcript.apply(event) }
            // Queue copy only; a live approval arrives as a server request (syncServerRequests).
            if !response["pending_approval"].isNull, transcript.approval?["rpc_id"].isNull != false { transcript.approval = response["pending_approval"] }
            if !events.contains(where: { $0["type"].string == "message.complete" }) { transcript.running = response["running"].bool }
        } else {
            let full = response["messages_omitted"].bool ? try await socket.call("session.resume", ["close_on_disconnect": false, "profile": .string(chat.profile), "session_id": .string(chat.storedID)]) : response
            try validate()
            // Reuse the first replay when the same response already carried the full snapshot.
            let fresh = response["messages_omitted"].bool
                ? try await socket.call("session.events.since", ["session_id": .string(runtime), "last_seen": 0], sessionProfile: chat.profile, timeout: 40)
                : replay
            try validate()
            let events = held.drain(replayed: fresh["events"].array, after: 0, session: runtime)
            transcript.recover(full, events: events, latestSequence: max(fresh["latest_seq"].int, events.map { $0["seq"].int }.max() ?? 0))
        }
        for (task, text) in transcript.sideReplies { sides.answer(task, text: text) }
        syncServerRequests()
        hydratedSelection = generation
        observeOpenChat(lastBoardState)
        for id in unsettled { await releaseAttachments(of: id) }
        markCurrentConversationRead()
        scheduleSave()
    }

    func newChat() {
        guard !sending, !voiceActive else { return }
        saveCurrent(); selectionGeneration = UUID(); opening = false; buffering = false; held = ReplayBuffer()
        selected = nil; transcript = Transcript(); draft = workspace.drafts[draftKey] ?? ""
        chatError = nil
    }

    func continueInNewChat() async {
        guard ownershipConflictContext == attachmentContext, !sending, !opening, !voiceActive,
              state == .connected, let socket else { return }
        let source = draftKey, text = draft, files = attachments
        let selection = selectionGeneration, connection = connectionGeneration, owner = profile
        opening = true
        defer { if selection == selectionGeneration { opening = false } }
        do {
            let result = try await socket.call("session.create", ["close_on_disconnect": false, "profile": .string(owner)])
            guard selection == selectionGeneration, connection == connectionGeneration, self.socket === socket else { return }
            guard !result["session_id"].string.isEmpty, !result["stored_session_id"].string.isEmpty else { throw RPCFailure("Hermes didn’t confirm the new chat.") }
            saveCurrent()
            workspace.drafts[source] = ""; attachmentDrafts[source] = nil
            selected = ChatSnapshot(storedID: result["stored_session_id"].string, runtimeID: result["session_id"].string, profile: owner, title: "New chat", epoch: socket.epoch)
            hydratedSelection = selectionGeneration
            transcript = Transcript(); draft = text; attachmentDrafts[draftKey] = files
            workspace.drafts[draftKey] = text; ownershipConflictContext = nil
            await persistNow()
        } catch { if selection == selectionGeneration, connection == connectionGeneration { notice = error.localizedDescription } }
    }

    func addAttachment(data: Data, name: String, mimeType: String, context: String) async throws {
        guard context == attachmentContext, !sending else { throw RPCFailure("You changed chats. Go back to add this file.") }
        guard data.count <= DraftAttachment.maximumBytes, !data.isEmpty else { throw RPCFailure("Choose a file of 10 MB or less that isn’t empty.") }
        guard attachments.count < DraftAttachment.maximumCount else { throw RPCFailure("Four attachments at most per message.") }
        let item = DraftAttachment(name: name, mimeType: mimeType, size: data.count)
        try await cache.saveAttachment(data, id: item.id)
        guard context == attachmentContext, !sending else { await cache.removeAttachment(item.id); throw CancellationError() }
        attachmentDrafts[draftKey, default: []].append(item)
        scheduleSave()
    }

    var attachmentContext: String { "\(activeConnection?.id.uuidString ?? "demo")|\(draftKey)" }

    func removeAttachment(_ item: DraftAttachment) {
        guard !sending else { return }
        attachmentDrafts[draftKey]?.removeAll { $0.id == item.id }
        Task { await cache.removeAttachment(item.id) }
        scheduleSave()
    }

    func send() async {
        guard canSend else { return }
        chatError = nil
        if demo { await demoReply(); return }
        do { _ = try await submit(draft.trimmingCharacters(in: .whitespacesAndNewlines), consumeDraft: true) }
        catch is CancellationError { }
        catch is RefusedMessage { }
        catch {
            if (error as? RPCFailure)?.sessionOwnedElsewhere == true || error.localizedDescription == RPCFailure.ownershipMessage { notice = error.localizedDescription }
            else { chatError = error.localizedDescription }
        }
    }

    /// A spoken turn never consumes the user's typed draft or its attachments.
    /// Chained voice turns pass `voiceTurn` (Hermes' fast `auxiliary.voice_chat` route);
    /// `interrupted` marks a turn that follows a barge-in over the previous reply.
    func sendVoice(_ text: String, liveContext: String? = nil, voiceTurn: Bool = false, interrupted: Bool = false) async throws -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RPCFailure("No words were heard. Try again.") }
        return try await submit(text, consumeDraft: false, liveContext: liveContext, voiceTurn: voiceTurn, interrupted: interrupted)
    }

    private func submit(_ input: String, consumeDraft: Bool, liveContext: String? = nil, voiceTurn: Bool = false, interrupted: Bool = false) async throws -> String {
        guard !sending, !opening, openingProfile == nil, transcript.lost == nil, !transcript.running, state == .connected, let socket else { throw RPCFailure("Hermes isn’t ready yet. Try again in a moment.") }
        let originalDraftKey = draftKey
        let generation = selectionGeneration
        let connection = connectionGeneration
        let pending = consumeDraft ? attachments : []
        var text = input
        if text.isEmpty { text = pending.allSatisfy(\.isImage) ? "What do you see in these images?" : "Look at these files." }
        sending = true
        let lease = BackgroundLease(name: "Send message to Hermes") { [weak self] in
            guard let self, connection == self.connectionGeneration, !self.connectionWanted else { return }
            // Expiration is a transport interruption, never an automatic resend/agent stop.
            self.suspendConnection()
        }
        defer {
            lease.end()
            if connection == connectionGeneration {
                sending = false
                if !connectionWanted { suspendConnection() }
                else if state != .connected { startReconnect() }
            }
        }
        func validate() throws {
            try Task.checkCancellation()
            guard generation == selectionGeneration, connection == connectionGeneration, self.socket === socket else { throw CancellationError() }
        }
        if selected == nil {
            let result = try await socket.call("session.create", ["close_on_disconnect": false, "profile": .string(profile)])
            try validate()
            selected = ChatSnapshot(storedID: result["stored_session_id"].string, runtimeID: result["session_id"].string, profile: profile, title: String(text.prefix(60)), epoch: socket.epoch)
            hydratedSelection = selectionGeneration
            attachmentDrafts[draftKey] = attachmentDrafts.removeValue(forKey: originalDraftKey)
            workspace.drafts[draftKey] = draft
            workspace.drafts[originalDraftKey] = nil
        }
        guard let chat = selected, !chat.runtimeID.isEmpty else { throw RPCFailure("Reopen this chat to send a message.") }
        let runtime = chat.runtimeID
        if consumeDraft, let command = SlashInput(text) {
            guard pending.isEmpty else { throw RPCFailure("Send attachments and commands in separate messages.") }
            if ["new", "reset", "clear"].contains(command.name) { throw RPCFailure("Tap New chat at the top to start a new chat.") }
            var current = command
            var result: JSONValue = .null
            for _ in 0..<4 {
                do { result = try await socket.call("command.dispatch", ["session_id": .string(runtime), "name": .string(current.name), "arg": .string(current.argument)], sessionProfile: chat.profile, timeout: 120) }
                catch let error as RPCFailure where error.code == 4018 {
                    result = try await socket.call("slash.exec", ["session_id": .string(runtime), "command": .string(current.text)], sessionProfile: chat.profile, timeout: 120)
                }
                try validate()
                if result["type"].string != "alias" { break }
                guard let alias = SlashInput(result["target"].string.hasPrefix("/") ? result["target"].string : "/" + result["target"].string) else { throw RPCFailure("Hermes didn’t understand that command.") }
                current = alias
            }
            switch result["type"].string {
            case "send", "skill":
                guard !result["message"].string.isEmpty else { throw RPCFailure("That command has nothing to send.") }
                text = result["message"].string
            case "prefill":
                draft = result["message"].string; scheduleSave(); return ""
            case "exec", "plugin", "":
                commandOutput = result["output"].string.isEmpty ? "Command sent to Hermes." : result["output"].string
                draft = ""; workspace.drafts[draftKey] = ""; await refreshCompletedHistory(); scheduleSave(); return ""
            default: throw RPCFailure("That command only works in the Hermes desktop app.")
            }
        }
        // A timed-out image attach has a known path: detach it before any new turn.
        for path in socket.sessionAuthority ? [] : imageCleanup[runtime] ?? [] {
            _ = try await socket.call("image.detach", ["session_id": .string(runtime), "path": .string(path)], sessionProfile: chat.profile)
            try validate()
        }
        imageCleanup[runtime] = nil
        var refs: [String] = []
        var imagePaths: [String] = []
        var uploaded: [DraftAttachment] = []
        do {
            for var item in pending {
                // Files uploaded for the other kind of gateway are sent again.
                if item.runtimeID != runtime || item.remotePath == nil || (item.isImage && socket.sessionAuthority != (item.remoteMime != nil)) {
                    let data = try await cache.attachment(item.id)
                    try validate()
                    let mime = item.mimeType
                    let dataURL = await Task.detached(priority: .userInitiated) { "data:\(mime);base64,\(data.base64EncodedString())" }.value
                    try validate()
                    item = try await socket.upload(item, dataURL: dataURL, to: runtime, profile: chat.profile)
                    try validate()
                    if let index = attachmentDrafts[draftKey]?.firstIndex(where: { $0.id == item.id }) { attachmentDrafts[draftKey]?[index] = item }
                    scheduleSave()
                }
                uploaded.append(item)
                if item.remoteMime != nil { continue }
                if item.isImage { imagePaths.append(item.remotePath!) }
                else if let ref = item.remoteReference, !ref.isEmpty { refs.append(ref) }
                else { throw RPCFailure("Hermes didn’t confirm the file.") }
            }
            for path in imagePaths {
                imageCleanup[runtime, default: []].append(path)
                await persistNow()
                try validate()
                try await socket.attachImage(path, to: runtime, profile: chat.profile)
                try validate()
            }
        } catch {
            // Keep cleanup paths even on cancellation/disconnect; never silently attach them to a later voice turn.
            throw error
        }
        let prompt = (refs + [text]).joined(separator: "\n\n")
        let display = text + (pending.isEmpty ? "" : "\n\n" + pending.map { "📎 " + $0.name }.joined(separator: "\n"))
        // The ID is chosen and saved before the first attempt. Every retry of this message reuses it.
        var optimistic = ChatMessage(role: "user", text: display, delivery: .sending, submissionID: UUID().uuidString)
        optimistic.createdAt = Date(); optimistic.prompt = prompt == display ? nil : prompt
        optimistic.attachments = uploaded.isEmpty ? nil : uploaded
        transcript.messages.append(optimistic)
        if consumeDraft {
            draft = ""; workspace.drafts[draftKey] = ""; workspace.drafts[originalDraftKey] = ""
            attachmentDrafts[draftKey] = nil
        }
        transcript.executionGeneration = nil
        transcript.toolSteps = []; transcript.running = true; transcript.activity = "Thinking…"; transcript.failure = nil
        await persistNow()
        do {
            try validate()
            var body = VoiceLiveProtocol.prompt(runtime: runtime, text: prompt, context: liveContext, voiceTurn: voiceTurn, interrupted: interrupted).object
            body["submission_id"] = optimistic.submissionID.map(JSONValue.string)
            if !uploaded.submitted.isEmpty { body["attachments"] = .array(uploaded.submitted) }
            PushNotifications.shared.expect(optimistic.submissionID, text: prompt, in: chat, over: http)
            let receipt = try await socket.call("prompt.submit", .object(body), sessionProfile: chat.profile)
            imageCleanup[runtime] = nil
            try validate()
            transcript.accepted(id: optimistic.id, receipt: receipt)
        } catch {
            guard generation == selectionGeneration, connection == connectionGeneration, self.socket === socket else { throw CancellationError() }
            // A history refresh may already have confirmed this turn while its RPC
            // acknowledgement was delayed. Never downgrade that authoritative receipt.
            let delivery = transcript.submissionFailed(id: optimistic.id, error: error)
            if delivery == .confirmed { await persistNow(); return optimistic.id }
            if delivery == .failed { PushNotifications.shared.stopExpecting(optimistic.submissionID, over: http) }
            if let refusal = error as? RPCFailure, refusal.sessionOwnedElsewhere {
                // Hermes rejects ownership before admitting or persisting this prompt.
                // Keep the draft, not a duplicate failed bubble in the transcript.
                transcript.messages.removeAll { $0.id == optimistic.id }
                transcript.running = false; transcript.activity = nil; transcript.failure = nil
                if consumeDraft {
                    attachmentDrafts[draftKey] = pending; draft = input
                    ownershipConflictContext = attachmentContext
                }
                await persistNow()
                throw RPCFailure(RPCFailure.ownershipMessage, code: refusal.code, reason: refusal.reason)
            }
            if delivery == .failed {
                // The bubble keeps the text, its files and the reason, with Retry and Discard.
                await persistNow()
                throw RefusedMessage()
            }
            // Keep the last known execution state. Resume will resolve receipt and
            // running status from Hermes; the person decides whether to send it again.
            await persistNow()
            if self.socket === socket {
                suspendConnection()
                if connectionWanted { startReconnect() }
            }
            throw CancellationError()

        }
        await releaseAttachments(of: optimistic.id)
        await persistNow()
        return optimistic.id
    }

    var controlBusy = false
    var sharedSession: Bool { socket?.sessionAuthority == true }

    func controlFailure(_ error: Error) {
        if let rpc = error as? RPCFailure, rpc.reason == "stale_generation" || rpc.message == "stale_generation" {
            chatError = "The run changed. Refreshing the chat. Your draft is saved."
            reattachSelected()
        } else if !(error is CancellationError) { chatError = error.localizedDescription }
    }

    func interruptVoice(connectionID: UUID?, profile expected: String, runtimeID: String) async throws {
        guard activeConnection?.id == connectionID, profile == expected,
              selected?.runtimeID == runtimeID, state == .connected, let socket else { throw CancellationError() }
        _ = try await socket.call("session.interrupt", try Transcript.control(runtimeID, generation: transcript.executionGeneration, authority: socket.sessionAuthority), sessionProfile: expected, timeout: 10)
        try Task.checkCancellation()
        guard activeConnection?.id == connectionID, profile == expected, selected?.runtimeID == runtimeID else { throw CancellationError() }
    }

    private func syncServerRequests() {
        guard let socket, let session = selected?.runtimeID else { return }
        let inbox = socket.requests
        let approval = inbox.payload(session: session, methods: ["approval"])
        let clarification = inbox.payload(session: session, methods: ["clarify"])
        let credential = inbox.payload(session: session, methods: ["sudo", "secret", "vault.code", "vault.unlock_prompt"])
        if approval != nil || transcript.approval?["rpc_id"].isNull == false { transcript.approval = approval }
        if clarification != nil || transcript.clarification?["rpc_id"].isNull == false { transcript.clarification = clarification }
        if credential != nil || transcript.credential?["rpc_id"].isNull == false { transcript.credential = credential }
    }

    @discardableResult func answerApproval(_ choice: String, request: JSONValue) async -> Bool {
        guard let selected, let socket else { return false }
        guard request["choices"].array.contains(.string(choice)) else { return false }
        let generation = selectionGeneration
        transcript.answeredApproval = request["request_id"].string
        do {
            if !request["prompt_id"].string.isEmpty {
                let result = try await socket.call("approval.respond", ["session_id": .string(selected.runtimeID), "prompt_id": request["prompt_id"], "execution_generation": request["execution_generation"], "choice": .string(choice)], sessionProfile: selected.profile)
                guard ["resolved", "already_resolved"].contains(result["status"].string) else { throw RPCFailure("Hermes didn’t confirm your answer.") }
                if generation == selectionGeneration { transcript.settlePrompt(request["prompt_id"].string) }
                if result["status"].string == "already_resolved" { notice = NotificationApproval.Outcome.alreadyAnswered.message; return false }
            } else if !request["rpc_id"].isNull { try await socket.answerRequest(request["rpc_id"].string, result: ["choice": .string(choice)]) }
            else {
                // Queue entry restored from `session.resume`: `resolved` is the number of entries settled.
                let result = try await socket.call("approval.respond", ["session_id": .string(selected.runtimeID), "request_id": request["request_id"], "choice": .string(choice)], sessionProfile: selected.profile)
                guard result["resolved"].int > 0 || result["resolved"].bool else {
                    if generation == selectionGeneration, transcript.approval?["request_id"] == request["request_id"] { transcript.approval = nil }
                    throw RPCFailure("This request is no longer active. Nothing was approved.")
                }
                if generation == selectionGeneration, transcript.approval?["request_id"] == request["request_id"] { transcript.approval = nil }
            }
            return true
        } catch {
            if generation == selectionGeneration { transcript.answeredApproval = nil }
            notice = error.localizedDescription; return false
        }
    }

    @discardableResult func answerClarification(_ text: String, request: JSONValue, qid: String? = nil) async -> Bool {
        guard let socket else { return false }
        let generation = selectionGeneration
        do {
            if let selected, !request["prompt_id"].string.isEmpty {
                let result = try await socket.call("clarify.respond", ["session_id": .string(selected.runtimeID), "prompt_id": request["prompt_id"], "execution_generation": request["execution_generation"], "answer": .string(text)], sessionProfile: selected.profile)
                guard ["resolved", "already_resolved"].contains(result["status"].string) else { throw RPCFailure("Hermes didn’t confirm your answer.") }
                if generation == selectionGeneration { transcript.settlePrompt(request["prompt_id"].string) }
                return true
            }
            // Legacy clarify is a server→client request only; every answer is locked per question id.
            guard !request["rpc_id"].isNull, let question = qid ?? request["questions"].array.first?["qid"].string, !question.isEmpty else {
                if generation == selectionGeneration { transcript.clarification = nil }
                throw RPCFailure("That question has expired.")
            }
            try await socket.lockAnswer(request["rpc_id"].string, question: question, answer: text)
            return true
        } catch { notice = error.localizedDescription; return false }
    }

    /// Cancels a clarification the way the desktop does: an empty answer set settles the request.
    @discardableResult func dismissClarification(request: JSONValue) async -> Bool {
        if !request["prompt_id"].string.isEmpty { return await answerClarification("", request: request) }
        guard let socket, !request["rpc_id"].isNull else { transcript.clarification = nil; return false }
        do { try await socket.answerRequest(request["rpc_id"].string, result: ["answers": [:]]); return true }
        catch { notice = error.localizedDescription; return false }
    }

    @discardableResult func answerCredential(_ value: String, request: JSONValue) async -> Bool {
        guard let socket else { return false }
        let generation = selectionGeneration
        do {
            guard !request["rpc_id"].isNull else {
                if generation == selectionGeneration { transcript.credential = nil }
                throw RPCFailure("That request has expired.")
            }
            try await socket.answerRequest(request["rpc_id"].string, result: ["value": .string(value)])
            return true
        } catch { notice = error.localizedDescription; return false }
    }

    func loadRoutines() async {
        guard let socket else { return }
        let owner = selected?.profile ?? profile
        let generation = connectionGeneration
        do {
            let result = try await socket.call("cron.manage", ["action": "list", "profile": .string(owner), "include_disabled": true])
            guard generation == connectionGeneration, owner == (selected?.profile ?? profile) else { return }
            guard result["scoped"].string == owner else { throw RPCFailure("Update Hermes to manage this agent’s routines.") }
            routines = result["jobs"].array.map(Routine.init)
        } catch { notice = error.localizedDescription }
    }

    func toggleRoutine(_ routine: Routine) async {
        guard let socket else { return }
        do {
            let result = try await socket.call("cron.manage", ["action": .string(routine.paused ? "resume" : "pause"), "profile": .string(selected?.profile ?? profile), "name": .string(routine.id)])
            try checkResult(result)
            await loadRoutines()
        } catch { notice = error.localizedDescription }
    }

    func createRoutine(name: String, prompt: String, schedule: String) async throws {
        guard let socket else { throw RPCFailure("Connect to Hermes to create a routine.") }
        let owner = selected?.profile ?? profile
        let result = try await socket.call("cron.manage", ["action": "add", "profile": .string(owner), "name": .string("[bot:\(owner)] \(name)"), "prompt": .string(prompt), "schedule": .string(schedule), "deliver": .string("bot-chat:\(owner)")])
        try checkResult(result)
        await loadRoutines()
    }

    func createBot(name: String, description: String, soul: String, clone: String) async throws {
        guard let socket else { throw RPCFailure("Connect to Hermes to create an agent.") }
        var params: [String: JSONValue] = ["name": .string(name), "description": .string(description), "soul": .string(soul), "share_auth": true, "no_alias": true]
        if !clone.isEmpty { params["clone_from"] = .string(clone) }
        let result = try await socket.call("profiles.create", .object(params), timeout: 90)
        try checkResult(result)
        try await refreshProfiles()
    }

    func editBot(name: String, description: String, soul: String) async throws {
        guard let socket else { return }
        let result = try await socket.call("profiles.configure", ["name": .string(name), "description": .string(description), "soul": .string(soul)])
        try checkResult(result)
        guard result["applied"]["soul"].bool && result["applied"]["description"].bool else { throw RPCFailure("Hermes didn’t confirm every change.") }
        try await refreshProfiles()
    }

    var visibleBots: [AgentProfile] {
        profiles.filter { $0.hidden != true || $0.name == profile }.sorted { ($0.pinned == true ? 0 : 1) < ($1.pinned == true ? 0 : 1) }
    }

    func editBotPresentation(name: String, title: String, pinned: Bool, hidden: Bool) async throws {
        guard let socket else { throw RPCFailure("Reconnect to Hermes first.") }
        let roster = try await socket.call("profiles.list")
        guard let row = roster["profiles"].array.first(where: { $0["name"].string == name }) else { throw RPCFailure("This agent no longer exists.") }
        var meta = row["ui_meta"]["hermes-bots"].object
        meta["title"] = .string(title); meta["pinned"] = .bool(pinned); meta["hidden"] = .bool(hidden)
        var params: [String: JSONValue] = ["name": .string(name), "ui_meta": ["hermes-bots": .object(meta)]]
        if !row["ui_meta_revisions"].isNull {
            params["ui_meta_expected_revisions"] = ["hermes-bots": .number(Double(row["ui_meta_revisions"]["hermes-bots"].int))]
        }
        let result = try await socket.call("profiles.configure", .object(params))
        guard result["applied"]["ui_meta"].bool else { throw RPCFailure("This agent changed somewhere else. Try again.") }
        try await refreshProfiles()
    }

    func deleteBot(_ name: String) async throws {
        guard name != "default", let http, state == .connected else { throw RPCFailure("The main agent can’t be deleted.") }
        let generation = connectionGeneration
        _ = try await http.request("/api/profiles/" + name, method: "DELETE")
        guard generation == connectionGeneration else { throw CancellationError() }
        if profile == name { await changeProfile("default") }
        workspace.chats = workspace.chats.filter { $0.value.profile != name }
        for chatKey in workspace.chatIndex.keys where chatKey.hasPrefix(name + ":") { workspace.chatIndex[chatKey] = nil }
        conversationActivity.remove(profile: name); sides.remove(profile: name)
        botConversations[name] = nil
        historyIndex.update([], profile: name)
        try await refreshProfiles(); await persistNow()
    }

    func describeBot(_ name: String) async throws -> JSONValue {
        guard let socket else { throw RPCFailure("Connect to Hermes to change this agent.") }
        return try await socket.call("profiles.describe", ["name": .string(name)])
    }

    func groupRequest(_ method: String, params: JSONValue = [:], connectionID: UUID) async throws -> JSONValue {
        guard activeConnection?.id == connectionID, state == .connected, let socket else { throw RPCFailure("Reconnect to this group’s server.") }
        let result = try await socket.call(method, params)
        guard activeConnection?.id == connectionID else { throw CancellationError() }
        return result
    }

    func speechSocket(connectionID: UUID?, profile expected: String) async throws -> URLSessionWebSocketTask {
        try await audioSocket("/api/audio/speak-stream", connectionID: connectionID, profile: expected)
    }

    /// An authenticated, profile-scoped audio WebSocket (`speak-stream`, `transcribe-stream`).
    func audioSocket(_ path: String, connectionID: UUID?, profile expected: String) async throws -> URLSessionWebSocketTask {
        guard activeConnection?.id == connectionID, profile == expected, let http, state == .connected else { throw RPCFailure("Reconnect this agent to talk.") }
        let generation = connectionGeneration
        let request = try await http.socketRequest(path: path, query: [URLQueryItem(name: "profile", value: expected)])
        guard generation == connectionGeneration, profile == expected else { throw CancellationError() }
        return http.socketSession.webSocketTask(with: request)
    }

    /// Each tool stays pinned to the server and profile that opened it.
    func toolRequest(_ path: String, method: String = "GET", body: JSONValue? = nil,
                     query: [URLQueryItem] = [], connectionID: UUID?, profile expectedProfile: String,
                     rpc: Bool = false, pinned: Bool = false) async throws -> JSONValue {
        guard activeConnection?.id == connectionID, pinned || profile == expectedProfile,
              let http, state == .connected else { throw RPCFailure("Reconnect to use this agent’s tools.") }
        let generation = connectionGeneration
        let result: JSONValue
        if rpc {
            guard let socket else { throw RPCFailure("Hermes is offline.") }
            var params = body?.object ?? [:]
            if !Self.profilelessMethods.contains(path) { params["profile"] = .string(expectedProfile) }
            result = try await socket.call(path, .object(params), timeout: ["cli.exec", "skills.manage", "session.compress", "profiles.create", "plugins.manage"].contains(path) ? 240 : 40)
        } else {
            var scopedBody = body?.object
            if scopedBody != nil { scopedBody?["profile"] = .string(expectedProfile) }
            result = try await http.request(path, method: method, body: scopedBody.map(JSONValue.object),
                query: query + [URLQueryItem(name: "profile", value: expectedProfile)])
        }
        try Task.checkCancellation()
        guard generation == connectionGeneration, pinned || profile == expectedProfile else { throw CancellationError() }
        try checkResult(result)
        return result
    }

    func checkResult(_ result: JSONValue) throws {
        // A native confirmation prompt (expensive model, consent) is an answer for the screen, not a failure.
        if result["confirm_required"].bool || result["consent_required"].bool { return }
        if result["ok"] == .bool(false) || result["success"] == .bool(false) || (!result["error"].isNull && result["error"] != false && result["error"] != "") {
            let reason = [result["error"].string, result["error"]["message"].string, result["reason"].string, result["message"].string].first { !$0.isEmpty }
            throw RPCFailure(reason ?? "Hermes couldn’t do that.")
        }
    }

    private func receive(_ event: JSONValue) {
        let type = event["type"].string
        // The task finds its question, so a side reply also lands while another chat is open.
        if type == "btw.complete", !event["payload"]["task_id"].string.isEmpty {
            sides.answer(event["payload"]["task_id"].string, text: event["payload"]["text"].string)
            Task { await persistNow() }   // Hermes keeps no copy of a side reply.
        }
        switch type {
        case "sessions.changed": scheduleListRefresh(); refreshBoardSoon()
        case "cron.changed": if !routines.isEmpty { Task { [weak self] in await self?.loadRoutines() } }
        default: break
        }
        if buffering {
            // Bounded: an overflow forces a full snapshot recovery instead of an exact replay.
            if held.held.count < 5_000 { held.held.append(event) } else { heldOverflow = true }
            return
        }
        if type == "session.reclaimed", let chat = selected, !chat.runtimeID.isEmpty,
           [event["session_id"].string, event["payload"]["session_id"].string].contains(chat.runtimeID) {
            reattachSelected(); return
        }
        guard let runtime = selected?.runtimeID, event["session_id"].string == runtime else { return }
        if let speechSink, !Transcript.isQueueReceipt(event) {
            switch type {
            case "message.delta" where !event["payload"]["text"].string.isEmpty:
                speechSink(.delta(runtime: runtime, text: event["payload"]["text"].string))
            case "message.complete":
                speechSink(.complete(runtime: runtime, text: event["payload"]["text"].string, status: event["payload"]["status"].string))
            case "error":
                speechSink(.complete(runtime: runtime, text: "", status: "error"))
            default: break
            }
        }
        if type == "message.delta", !event["payload"]["text"].string.isEmpty,
           transcript.messages.last?.streaming != true {
            // First visible token bypasses batching; later fragments stay capped at ~30 fps.
            flushStream(); transcript.apply(event); scheduleSave(delay: Self.streamingSaveDelay); return
        }
        if type == "message.delta" || type == "reasoning.delta" || type == "thinking.delta" {
            streamEvents.append(event)
            if streamTask == nil {
                streamTask = Task { [weak self] in
                    // Cancelled only by flushStream, which has already delivered the batch.
                    do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
                    self?.flushStream()
                }
            }
        } else {
            flushStream(); transcript.apply(event); scheduleSave()
            if type == "message.complete", !transcript.running {
                Task { [weak self] in await self?.refreshCompletedHistory(); try? await self?.refreshSessions() }
            }
        }
    }

    /// Hermes reclaimed the live runtime (idle reaper, owner restart): bind the chat again.
    func reattachSelected() {
        guard let chat = selected, state == .connected else { return }
        selected?.runtimeID = ""; hydratedSelection = nil
        let generation = selectionGeneration
        Task { [weak self] in
            do { try await self?.attach(chat, generation: generation) }
            catch is CancellationError { }
            catch { if let self, generation == self.selectionGeneration { self.notice = error.localizedDescription } }
        }
    }

    func refreshCompletedHistory() async {
        guard let socket, let chat = selected, !transcript.running else { return }
        let generation = selectionGeneration
        let sequence = transcript.lastSequence
        do {
            let history = try await socket.call("session.history", ["session_id": .string(chat.runtimeID)], sessionProfile: chat.profile)
            guard generation == selectionGeneration, sequence == transcript.lastSequence, !transcript.running, !sending else { return }
            transcript.hydrate(history)
            scheduleSave()
        } catch { /* The streamed final answer remains visible; retry on the next attach. */ }
    }

    func flushStream() {
        streamTask?.cancel(); streamTask = nil
        let events = streamEvents; streamEvents.removeAll(keepingCapacity: true)
        for event in events where event["session_id"].string == selected?.runtimeID { transcript.apply(event) }
        if !events.isEmpty { scheduleSave(delay: Self.streamingSaveDelay) }
    }

    private static let streamingSaveDelay = Duration.seconds(8)

    func draftChanged() { workspace.drafts[draftKey] = draft; scheduleSave() }

    func isUnread(_ conversation: Conversation) -> Bool {
        conversationActivity.isUnread(profile: conversation.profile, id: conversation.id)
    }

    func hasUnread(profile: String) -> Bool { conversationActivity.hasUnread(profile: profile) }
    func lastVisited(profile: String) -> Date? { conversationActivity.lastVisited(profile: profile) }

    func markConversationRead(_ conversation: Conversation) {
        conversationActivity.markRead(profile: conversation.profile, id: conversation.id)
        scheduleSave()
    }

    func conversationStatus(_ conversation: Conversation) -> String? {
        if selected?.storedID == conversation.id, selected?.profile == conversation.profile {
            if transcript.approval != nil { return "Needs approval" }
            if transcript.clarification != nil || transcript.credential != nil { return "Needs your answer" }
            if transcript.running { return "Working" }
        } else if let live = board.live[conversation.profile]?.first(where: { $0.id == conversation.id }) {
            return live.state == .needsYou ? "Needs you" : "Working"
        }
        return isUnread(conversation) ? "Unread" : nil
    }

    func observeConversations(_ rows: [Conversation], establishesBaseline: Bool = true, baselineProfile: String? = nil) {
        conversationActivity.observe(rows, establishesBaseline: establishesBaseline, emptyProfile: baselineProfile)
        markCurrentConversationRead()
        scheduleSave()
    }

    func setChatVisible(_ visible: Bool) {
        chatVisible = visible
        refreshPresence()
        if visible { markCurrentConversationRead(); clearDeliveredForSelected() }
    }

    /// An automatic alert is redundant while its conversation is on screen or a voice call is running.
    private func suppressesBanner(for envelope: NotificationEnvelope) -> Bool {
        if voiceActive { return true }
        guard foreground, chatVisible, let connection = activeConnection, let selected, let session = envelope.sessionID else { return false }
        return envelope.connectionID == connection.id && envelope.profile == selected.profile && session == selected.storedID
    }

    func clearDeliveredForSelected() {
        guard !demo, foreground, chatVisible, let connection = activeConnection, let selected else { return }
        PushNotifications.shared.clearDelivered(connection: connection.id, profile: selected.profile, session: selected.storedID)
    }

    /// Presence follows the conversation on screen, or the voice call (which also runs in the background).
    private func refreshPresence() {
        var target: PresenceBeacon.Target?
        if !demo, let connection = activeConnection, let selected, http != nil, state == .connected,
           PushNotifications.shared.enabled.contains(connection.id), voiceActive || (foreground && chatVisible) {
            target = .init(connectionID: connection.id, profile: selected.profile, sessionID: selected.storedID)
        }
        presence.update(target)
    }

    func markCurrentConversationRead() {
        guard foreground, chatVisible, !opening, let selected,
              demo || (hydratedSelection == selectionGeneration && !selected.runtimeID.isEmpty && state == .connected) else { return }
        conversationActivity.markRead(profile: selected.profile, id: selected.storedID)
        scheduleSave()
    }

    func key(_ profile: String, _ stored: String) -> String { "\(profile):\(stored)" }

    func saveCurrent() {
        flushStream()
        workspace.imageCleanup = imageCleanup
        workspace.attachments = attachmentDrafts
        workspace.activity = conversationActivity
        workspace.botConversations = botConversations
        workspace.drafts[draftKey] = draft
        workspace.profile = profile; workspace.sides = sides
        // `selected` is not reassigned here: that would invalidate every view reading it twice a second.
        if let chat = selected, !chat.storedID.isEmpty {
            let chatKey = key(chat.profile, chat.storedID)
            var hasher = Hasher()
            hasher.combine(transcript.lastSequence); hasher.combine(transcript.messages.count)
            hasher.combine(chat.runtimeID); hasher.combine(chat.title); hasher.combine(chat.epoch)
            for message in transcript.messages.suffix(3) { hasher.combine(message.id); hasher.combine(message.text.count); hasher.combine(message.delivery); hasher.combine(message.intent) }
            let fingerprint = hasher.finalize()
            if chatFingerprints[chatKey] != fingerprint || workspace.chats[chatKey] == nil {
                var stored = chat
                stored.messages = Array(transcript.messages.suffix(500))
                stored.lastSequence = transcript.lastSequence
                workspace.chats[chatKey] = stored
                chatFingerprints[chatKey] = fingerprint
                dirtyChats.insert(chatKey)
            }
            workspace.chatIndex[chatKey] = Date()
            let waits = transcript.messages.contains { $0.delivery == .waiting }
            if waits { workspace.waiting = (workspace.waiting ?? []).union([chatKey]) } else { workspace.waiting?.remove(chatKey) }
        }
        workspace.selected = selected.flatMap { $0.storedID.isEmpty ? nil : key($0.profile, $0.storedID) }
    }

    /// The chat stays in memory once loaded; otherwise it is read from its own cache file.
    func loadChat(_ chatKey: String?) async -> ChatSnapshot? {
        guard let chatKey else { return nil }
        if let chat = workspace.chats[chatKey] { return chat }
        guard !demo, let connection = activeConnection, workspace.chatIndex[chatKey] != nil else { return nil }
        let generation = connectionGeneration
        let chat = await cache.read(ChatSnapshot.self, key: LocalCache.chatKey(connection: connection.id.uuidString, chat: chatKey))
        guard generation == connectionGeneration else { return nil }
        if let chat, workspace.chats[chatKey] == nil { workspace.chats[chatKey] = chat }
        return workspace.chats[chatKey]
    }

    /// Saves a chat that is not on screen.
    func store(_ chat: ChatSnapshot) {
        let chatKey = key(chat.profile, chat.storedID)
        workspace.chats[chatKey] = chat; dirtyChats.insert(chatKey)
        if chat.messages.contains(where: { $0.delivery == .waiting }) { workspace.waiting = (workspace.waiting ?? []).union([chatKey]) }
        else { workspace.waiting?.remove(chatKey) }
        scheduleSave()
    }

    /// `delay` is how long changes are gathered before the write. Streamed text uses a long one: the reply is
    /// recoverable from the server (`events.since`), and rewriting the chat file every second drains the battery.
    func scheduleSave(delay: Duration = .milliseconds(700)) {
        guard !demo else { return }
        let due = ContinuousClock.now + delay
        if saveTask != nil {
            // A write in flight gets another one after it. The slow save of a streaming reply never holds back a sooner one.
            guard let waiting = saveDue else { saveAgain = min(saveAgain ?? delay, delay); return }
            guard due < waiting else { return }
            saveTask?.cancel()
        }
        saveDue = due
        let generation = connectionGeneration
        saveTask = Task { [weak self] in
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            guard let self, generation == self.connectionGeneration, !Task.isCancelled else { return }
            self.saveAgain = nil; self.saveDue = nil
            await self.persistNow()
            guard generation == self.connectionGeneration else { return }
            self.saveTask = nil
            if let delay = self.saveAgain { self.saveAgain = nil; self.scheduleSave(delay: delay) }
        }
    }

    func persistNow() async {
        guard !demo, let activeConnection else { return }
        publishAgents()
        let connection = activeConnection.id.uuidString
        saveCurrent()
        workspace.profiles = profiles; workspace.sessions = sessions; workspace.historyIndex = historyIndex
        // Keep the most recently used chats (and always the open one); forget the rest.
        let current = workspace.selected
        let pruned = workspace.chatIndex.sorted { $0.value > $1.value }.dropFirst(CachedWorkspace.chatLimit).map(\.key)
            .filter { $0 != current && workspace.waiting?.contains($0) != true }
        for chatKey in pruned {
            workspace.chatIndex[chatKey] = nil; workspace.chats[chatKey] = nil
            chatFingerprints[chatKey] = nil; dirtyChats.remove(chatKey)
        }
        let changed = dirtyChats.compactMap { chatKey in workspace.chats[chatKey].map { (chatKey, $0) } }
        dirtyChats.removeAll()
        do {
            // Chats first: a message must be on disk before the draft it came from is cleared.
            let saved = workspace
            for (chatKey, chat) in changed { try await cache.save(chat, key: LocalCache.chatKey(connection: connection, chat: chatKey)) }
            try await cache.save(saved, key: connection)
            for chatKey in pruned { try? await cache.remove(LocalCache.chatKey(connection: connection, chat: chatKey)) }
            workspace.migratedChats = false
        } catch {
            dirtyChats.formUnion(changed.map(\.0))
            notice = "This iPhone couldn’t save its copy. Your chats are safe on Hermes."
        }
    }

    func removeConnection(_ connection: SavedConnection) async {
        let push = PushNotifications.shared
        if push.enabled.contains(connection.id) {
            await push.setEnabled(false, for: connection)
            guard !push.enabled.contains(connection.id) else {
                notice = "Reconnect to this server first, so it can stop its alerts."
                return
            }
        }
        if activeConnection?.id == connection.id {
            saveTask?.cancel(); saveTask = nil; reconnectTask?.cancel(); reconnectTask = nil
            socket?.close(); http?.invalidate(); http = nil; socket = nil
            connectionGeneration = UUID(); selectionGeneration = UUID()
            resetAvatars()
            activeConnection = nil; selected = nil; profiles = []; sessions = []; draft = ""
            transcript = Transcript(); workspace = CachedWorkspace(); historyIndex = ConversationIndex(); attachmentDrafts = [:]; state = .offline
            conversationActivity = ConversationActivity(); botConversations = [:]; chatError = nil; toast = nil
            sides = SideChats(); board = AgentBoard(); recent = [:]; problem = nil
        }
        Keychain.delete(connection.id.uuidString)
        NotificationKeyStore.remove(for: connection.id)
        connections.removeAll { $0.id == connection.id }
        publishAgents()
        try? await cache.remove(connection.id.uuidString + "-avatars")
        await cache.removeChats(connection: connection.id.uuidString)
        do { try await cache.remove(connection.id.uuidString); try await cache.remove(connection.id.uuidString + "-groups"); try await cache.save(connections, key: "connections") }
        catch { notice = error.localizedDescription }
    }

    func loadDemo() {
        resetAvatars()
        demo = true; state = .connected; hasBotProtocol = true
        profiles = [
            ["name": "default", "display_name": "Hermes", "description": "Your everyday assistant.", "model": "Hermes 4", "skill_count": 12],
            ["name": "research", "display_name": "Atlas", "description": "Research and fact-checking.", "model": "Hermes 4", "skill_count": 8],
            ["name": "studio", "display_name": "Studio", "description": "Writing and creative projects.", "model": "Hermes 4", "skill_count": 6]
        ].map { AgentProfile(.object($0)) }
        selected = ChatSnapshot(storedID: "demo-default", profile: "default", title: "Hermes")
        transcript.messages = [
            .init(role: "user", text: "I'd like a lighter day."),
            .init(role: "assistant", text: "Let’s make room.\n\nChoose **one thing** that would make today a good day. The rest can wait.\n\nWhat matters most to you today?")
        ]
        sessions = []
        // Preview history uses the same rows and navigation as a connected profile.
        for agent in profiles {
            let examples = [
                ("demo-\(agent.name)", "A lighter day", "Pick what matters and leave room for the rest.", 0),
                ("demo-\(agent.name)-idea", "Project notes", "Turn an idea into a workable plan.", 0),
                ("demo-\(agent.name)-week", "Plan the week", "Three priorities, a few appointments and time for yourself.", 1),
                ("demo-\(agent.name)-read", "A little curiosity", "Readings, inspirations and things to explore.", 4)
            ]
            for (index, item) in examples.enumerated() {
                let date = Calendar.current.date(byAdding: .day, value: -item.3, to: Date())!.addingTimeInterval(Double(-index * 1200))
                sessions.append(Conversation(["id": .string(item.0), "title": .string(item.1), "preview": .string(item.2), "last_active": .number(date.timeIntervalSince1970)], profile: agent.name))
                if index > 0 { workspace.chats[key(agent.name, item.0)] = ChatSnapshot(storedID: item.0, profile: agent.name, title: item.1, messages: [.init(role: "assistant", text: item.2)]) }
            }
        }
        for index in sessions.indices { sessions[index].messageCount = 2 }
        conversationActivity.observe(sessions)
        // A representative unread conversation uses the same local reading model as real history.
        for index in sessions.indices where sessions[index].id.hasSuffix("-idea") {
            sessions[index].messageCount = 3
            sessions[index].preview = "A new idea to explore together."
        }
        conversationActivity.observe(sessions)
        conversationActivity.visit(profile: "default")
        if ProcessInfo.processInfo.arguments.contains("--demo-onboarding") { demo = false; connections = []; activeConnection = nil; selected = nil; profiles = []; state = .offline }
    }

    func openDemoBot(_ bot: AgentProfile) {
        saveCurrent()
        let storedID = "demo-\(bot.name)"
        selected = workspace.chats[key(bot.name, storedID)] ?? ChatSnapshot(storedID: storedID, profile: bot.name, title: bot.title)
        profile = bot.name
        chatError = nil; conversationActivity.visit(profile: bot.name)
        conversationActivity.markRead(profile: bot.name, id: storedID)
        transcript = Transcript(messages: selected?.messages ?? [])
        draft = workspace.drafts[draftKey] ?? ""
        if transcript.messages.isEmpty {
            transcript.messages = [.init(role: "assistant", text: "Hi, I’m \(bot.title). \(bot.detail)\n\nWhat should we work on?")]
        }
    }

    private func demoReply() async {
        let text = draft; draft = ""
        transcript.messages.append(.init(role: "user", text: text))
        transcript.running = true
        for word in "This is a demo. Connect to your Hermes server to see your own agents, chats and tools.".split(separator: " ") {
            try? await Task.sleep(for: .milliseconds(60))
            transcript.apply(["type": "message.delta", "payload": ["text": .string(String(word) + " ")]])
        }
        if let i = transcript.messages.indices.last { transcript.messages[i].streaming = false }
        transcript.running = false
    }
}
