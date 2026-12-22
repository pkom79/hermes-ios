import SwiftUI
import Observation

/// « Messagerie — the desktop Messaging page (apps/desktop/src/app/messaging). Platforms:
/// `/api/messaging/platforms` (hermes_cli/web_routers/messaging.py), pairing: `/api/pairing`
/// (ops.py), gateway lifecycle: `/api/gateway/{start,restart}` (ops.py, actions.py).
struct MessagingSettingsView: View {
    let app: AppModel
    @State private var scope: String
    @State private var store: AccountsMessagingStore
    @State private var search = ""
    @State private var restarting = false

    init(app: AppModel, profile: String? = nil) {
        self.app = app
        let name = profile ?? app.profile
        _scope = State(initialValue: name)
        _store = State(initialValue: AccountsMessagingStore(tools: NativeToolSession(app, profile: name)))
    }

    private var profileTitle: String { app.profiles.first { $0.name == scope }?.title ?? scope }
    private var filtered: [JSONValue] {
        store.platforms.filter { search.isEmpty || "\($0["name"].string) \($0["description"].string)".localizedCaseInsensitiveContains(search) }
    }
    private var active: [JSONValue] { filtered.filter { $0["enabled"].bool || $0["configured"].bool } }
    private var available: [JSONValue] { filtered.filter { !$0["enabled"].bool && !$0["configured"].bool } }

    var body: some View {
        AppList {
            AppSearchSection(text: $search, prompt: "Search in the mail…")
            if app.demo { AccountsDemoNotice() }
            AccountsScopeSection(app: app, profile: $scope,
                note: "Tokens, access lists and channels of \(profileTitle). They live in the .env and config.yaml of this profile on the server. Two agents cannot share the same bot.")
            ToolFeedback(tools: store.tools)
            if store.loaded { gatewaySection }
            if !store.loaded && store.loading {
                SkeletonRows(count: 4)
            }
            if !active.isEmpty { Section("Your channels") { ForEach(active, id: \.["id"].string) { link($0) } } }
            if !available.isEmpty { Section("Available") { ForEach(available, id: \.["id"].string) { link($0) } } }
        }.modernList().navigationTitle("Messaging").navigationBarTitleDisplayMode(.inline)
            .task(id: scope) {
                if store.tools.profile != scope { store = AccountsMessagingStore(tools: NativeToolSession(app, profile: scope)) }
                await store.load()
            }
            .refreshable { await store.load() }
            .appConfirm("Restarting the courier gateway?", isPresented: $restarting) {
                Button(store.gatewayRunning ? "Restart Now" : "Start") { Task { await store.restartGateway() } }
            } message: { Text("Channels of \(profileTitle). The current conversations on Telegram, Discord… can be briefly interrupted.") }
    }

    @ViewBuilder private var gatewaySection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(AppTheme.accent).frame(width: 26)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Messaging gateway").font(.subheadline.weight(.medium))
                    AccountsStatusLabel(set: store.gatewayRunning, text: store.gatewayRunning ? "On" : "Messaging gateway stopped")
                }
                Spacer(minLength: 8)
                Button(store.gatewayRunning ? "Restart" : "Start") { restarting = true }
                    .font(.caption.weight(.semibold)).buttonStyle(.borderless).disabled(store.tools.busy || app.demo)
            }.padding(.vertical, 4)
            if let notice = store.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
        } footer: {
            if store.restartNeeded { Text("Saved. Restart the email gateway to apply the new settings.").foregroundStyle(AppTheme.accent) }
        }
    }

    private func link(_ platform: JSONValue) -> some View {
        let id = platform["id"].string
        let pending = store.pending(for: id).count
        return NavigationLink { AccountsPlatformView(store: store, platformID: id, profileTitle: profileTitle) } label: {
            HStack(spacing: 12) {
                Image(systemName: Self.symbol(id)).font(.system(size: 17)).foregroundStyle(AppTheme.color(id)).frame(width: 30, height: 30)
                    .background(AppTheme.color(id).opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 4) {
                    Text(platform["name"].string).font(.subheadline.weight(.medium))
                    AccountsStatusLabel(set: platform["state"].string == "connected", text: Self.state(platform["state"].string))
                }
                Spacer(minLength: 0)
                if pending > 0 {
                    Text("\(pending)").font(.caption2.weight(.bold)).foregroundStyle(.white).padding(.horizontal, 7).padding(.vertical, 3)
                        .background(AppTheme.accent, in: Capsule()).accessibilityLabel("\(pending) pending approval requests")
                }
            }.padding(.vertical, 3)
        }.accessibilityIdentifier("messaging-" + id)
    }

    static func state(_ value: String) -> String {
        ["connected": "Connected", "connecting": "Connection", "disabled": "Off", "fatal": "Error",
         "gateway_stopped": "Messaging gateway stopped", "not_configured": "Requires configuration",
         "pending_restart": "Restarting required", "retrying": "New attempt", "startup_failed": "Start-up failed"][value] ?? (value.isEmpty ? "Unknown" : value)
    }

    static func symbol(_ id: String) -> String {
        ["telegram": "paperplane", "discord": "gamecontroller", "slack": "number", "signal": "lock.shield", "whatsapp": "phone.bubble",
         "matrix": "square.grid.3x3", "email": "envelope", "sms": "message", "webhook": "arrow.triangle.branch", "api_server": "server.rack",
         "mattermost": "bubble.left.and.bubble.right", "imessage": "message.fill", "teams": "person.3"][id] ?? "bubble.left"
    }
}

@MainActor @Observable
final class AccountsMessagingStore {
    let tools: NativeToolSession
    var platforms: [JSONValue] = []
    var pairing: JSONValue = [:]
    var loaded = false
    var loading = false
    var restartNeeded = false
    var notice: String?
    var gatewayRunning: Bool { platforms.contains { $0["gateway_running"].bool } }

    init(tools: NativeToolSession) { self.tools = tools }

    func platform(_ id: String) -> JSONValue? { platforms.first { $0["id"].string == id } }
    func pending(for id: String) -> [JSONValue] { pairing["pending"].array.filter { $0["platform"].string == id } }
    func approved(for id: String) -> [JSONValue] { pairing["approved"].array.filter { $0["platform"].string == id } }

    func load() async {
        if tools.app.demo { platforms = Self.demo; loaded = true; return }
        loading = true
        defer { loading = false }
        do {
            platforms = try await tools.request("/api/messaging/platforms")["platforms"].array
            loaded = true
            pairing = (try? await tools.request("/api/pairing")) ?? [:]
        } catch is CancellationError {
        } catch { tools.error = error.localizedDescription }
    }

    /// PUT /api/messaging/platforms/{id} — `enabled`, `env` (non-empty values) and `clear_env`.
    @discardableResult func update(_ id: String, enabled: Bool? = nil, env: [String: String] = [:], clear: [String] = []) async -> Bool {
        var done = false
        await tools.perform {
            var body: [String: JSONValue] = ["env": .object(env.mapValues(JSONValue.string)), "clear_env": .array(clear.map(JSONValue.string))]
            if let enabled { body["enabled"] = .bool(enabled) }
            let result = try await tools.request("/api/messaging/platforms/" + Accounts.segment(id), method: "PUT", body: .object(body))
            if result["hot_served"].bool { notice = "Applied to the gateway running." }
            else if gatewayRunning { restartNeeded = true }
            done = true
        }
        if done { await load() }
        return done
    }

    func restartGateway() async {
        await tools.perform {
            _ = try await tools.request(gatewayRunning ? "/api/gateway/restart" : "/api/gateway/start", method: "POST")
            restartNeeded = false
            notice = gatewayRunning ? "Restarting the ongoing gateway…" : "Starting the gateway in progress…"
        }
        try? await Task.sleep(for: .seconds(4))
        await load()
    }

    func approve(_ request: JSONValue) async {
        await tools.perform {
            _ = try await tools.request("/api/pairing/approve", method: "POST",
                body: ["platform": .string(request["platform"].string), "request_id": .string(request["request_id"].string)])
        }
        await load()
    }

    func revoke(_ user: JSONValue) async {
        await tools.perform {
            _ = try await tools.request("/api/pairing/revoke", method: "POST",
                body: ["platform": .string(user["platform"].string), "user_id": .string(user["user_id"].string)])
        }
        await load()
    }

    private static let demo: [JSONValue] = [
        ["id": "telegram", "name": "Telegram", "description": "Talk to your agent from Telegram.", "enabled": true, "configured": true,
         "gateway_running": true, "state": "connected", "env_vars": [["key": "TELEGRAM_BOT_TOKEN", "required": true, "is_set": true, "is_password": true, "prompt": "Bot token", "redacted_value": "«redacted:123…wxyz»"]]],
        ["id": "discord", "name": "Discord", "description": "A Discord bot for your servers.", "enabled": false, "configured": false, "state": "disabled",
         "env_vars": [["key": "DISCORD_BOT_TOKEN", "required": true, "is_set": false, "is_password": true, "prompt": "Bot token"]]],
        ["id": "slack", "name": "Slack", "description": "Your agent in Slack.", "enabled": false, "configured": false, "state": "disabled", "env_vars": []]
    ]
}

/// One platform: enable, credentials, allowlists, test, pairing — like a desktop Messaging card.
private struct AccountsPlatformView: View {
    let store: AccountsMessagingStore
    let platformID: String
    let profileTitle: String
    @State private var drafts: [String: String] = [:]
    @State private var showAdvanced = false
    @State private var testResult: (ok: Bool, text: String)?
    @State private var telegramSetup = false
    @State private var clearing: String?
    private var platform: JSONValue { store.platform(platformID) ?? [:] }
    private var fields: [JSONValue] { platform["env_vars"].array }
    private var name: String { platform["name"].string }

    private var changes: [String: String] {
        var result: [String: String] = [:]
        for field in fields {
            let key = field["key"].string
            guard let draft = drafts[key]?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            if field["is_list"].bool { if draft != field["value"].string, !draft.isEmpty { result[key] = draft } }
            else if !draft.isEmpty { result[key] = draft }
        }
        return result
    }
    private var clearedLists: [String] {
        fields.filter { $0["is_list"].bool && $0["is_set"].bool && drafts[$0["key"].string]?.trimmingCharacters(in: .whitespaces) == "" }.map { $0["key"].string }
    }

    var body: some View {
        AppForm {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Image(systemName: MessagingSettingsView.symbol(platformID)).font(.system(size: 20)).foregroundStyle(AppTheme.color(platformID))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(name).font(.headline)
                            AccountsStatusLabel(set: platform["state"].string == "connected", text: MessagingSettingsView.state(platform["state"].string))
                        }
                    }
                    if !platform["description"].string.isEmpty { Text(platform["description"].string).font(.caption).foregroundStyle(.secondary) }
                    if !platform["error_message"].string.isEmpty { Text(platform["error_message"].string).font(.caption).foregroundStyle(AppTheme.accent) }
                    if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
                }.padding(.vertical, 4)
                Toggle("Enabled", isOn: Binding(get: { platform["enabled"].bool }, set: { value in
                    Task { await store.update(platformID, enabled: value) }
                })).disabled(store.tools.busy || store.tools.app.demo)
                if let docs = URL(string: platform["docs_url"].string), docs.scheme == "https" {
                    Link(destination: docs) { Label("Open configuration guide", systemImage: "book") }
                }
            } footer: {
                if !platform["ingress_url"].string.isEmpty { Text("Served on the shared lister of the gateway to \(platform["ingress_url"].string)") }
            }
            if platformID == "telegram" {
                Section {
                    Button { telegramSetup = true } label: { Label("Create a bot with Telegram", systemImage: "paperplane") }
                        .disabled(store.tools.app.demo)
                } footer: { Text("Opens Telegram on this iPhone to create the bot, then Hermes records its token and allows you automatically.") }
            }
            ToolFeedback(tools: store.tools)
            let basic = fields.filter { !$0["advanced"].bool }, advanced = fields.filter { $0["advanced"].bool }
            if fields.isEmpty {
                Section { Text("This platform does not require tokens here. Use the configuration guide above, then activate it.").font(.subheadline).foregroundStyle(.secondary) }
            }
            if !basic.isEmpty { Section("Credentials") { ForEach(basic, id: \.["key"].string) { fieldRow($0) } } }
            if !advanced.isEmpty {
                Section {
                    DisclosureGroup("Advanced (\(advanced.count))", isExpanded: $showAdvanced) { ForEach(advanced, id: \.["key"].string) { fieldRow($0) } }
                }
            }
            if !fields.isEmpty {
                Section {
                    Button("Save Changes") {
                        let env = changes, clear = clearedLists
                        Task { if await store.update(platformID, env: env, clear: clear) { drafts = [:] } }
                    }.disabled((changes.isEmpty && clearedLists.isEmpty) || store.tools.busy || store.tools.app.demo)
                } footer: { Text("Secret values are sent to the server of \(profileTitle), then erased from this form.") }
            }
            Section {
                Button { Task { await test() } } label: { Label("Test Connection", systemImage: "checkmark.seal") }
                    .disabled(store.tools.busy || store.tools.app.demo)
                if let testResult { Label(testResult.text, systemImage: testResult.ok ? "checkmark.circle" : "exclamationmark.triangle").font(.subheadline).foregroundStyle(testResult.ok ? .green : .orange) }
            }
            pairingSections
        }.modernList().navigationTitle(name).navigationBarTitleDisplayMode(.inline)
            .onDisappear { drafts = [:] }
            .sheet(isPresented: $telegramSetup) { AccountsTelegramSetup(store: store) }
            .appConfirm("Clear \(clearing ?? "") ?", isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } })) {
                Button("Clear", role: .destructive) {
                    guard let key = clearing else { return }; clearing = nil
                    Task { await store.update(platformID, clear: [key]) }
                }
            }
    }

    private var hint: String? {
        switch platform["state"].string {
        case "pending_restart": "Restart the gateway (previous screen) to apply this change."
        case "gateway_stopped": "Start the gateway (previous screen) to log in."
        default: nil
        }
    }

    @ViewBuilder private func fieldRow(_ field: JSONValue) -> some View {
        let key = field["key"].string
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(field["prompt"].string.isEmpty ? key : field["prompt"].string).font(.subheadline.weight(.medium))
                if field["required"].bool { Text("Required").font(.caption2.weight(.semibold)).foregroundStyle(AppTheme.accent) }
            }
            Text(key).font(.caption2.monospaced()).foregroundStyle(.tertiary)
            if field["is_list"].bool {
                TextField("Identifiers separated by commas", text: Binding(get: { drafts[key] ?? field["value"].string }, set: { drafts[key] = $0 }))
                    .textInputAutocapitalization(.never).autocorrectionDisabled().font(.callout.monospaced())
            } else if field["is_password"].bool {
                SecureField(field["is_set"].bool ? "Replace current value" : "Paste Value", text: Binding(get: { drafts[key] ?? "" }, set: { drafts[key] = $0 }))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } else {
                TextField(field["is_set"].bool ? "Replace current value" : "Value", text: Binding(get: { drafts[key] ?? "" }, set: { drafts[key] = $0 }))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            HStack {
                if !field["is_list"].bool {
                    AccountsStatusLabel(set: field["is_set"].bool, text: field["is_set"].bool ? "Credentials \(Accounts.maskedHint(field["redacted_value"].string))" : "Undefined")
                }
                Spacer(minLength: 0)
                if field["is_set"].bool && !field["is_list"].bool {
                    Button("Clear", role: .destructive) { clearing = key }.font(.caption).buttonStyle(.borderless)
                }
            }
            if !field["help"].string.isEmpty || !field["description"].string.isEmpty {
                Text(field["help"].string.isEmpty ? field["description"].string : field["help"].string).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4)
    }

    @ViewBuilder private var pairingSections: some View {
        let pending = store.pending(for: platformID), approved = store.approved(for: platformID)
        if !pending.isEmpty {
            Section("Pending requests (\(pending.count))") {
                ForEach(Array(pending.enumerated()), id: \.offset) { _, request in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(request["user_name"].string.isEmpty ? request["user_id"].string : request["user_name"].string).font(.subheadline)
                            Text(request["age_minutes"].int < 1 ? "just now" : "ago \(request["age_minutes"].int) min").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Approve") { Task { await store.approve(request) } }.buttonStyle(.borderless)
                            .disabled(store.tools.busy || request["request_id"].string.isEmpty)
                    }
                }
            }
        }
        if !approved.isEmpty {
            Section("Approved users (\(approved.count))") {
                ForEach(Array(approved.enumerated()), id: \.offset) { _, user in
                    HStack {
                        Text(user["user_name"].string.isEmpty ? user["user_id"].string : user["user_name"].string).font(.subheadline)
                        Spacer()
                        Button("Revoke", role: .destructive) { Task { await store.revoke(user) } }.buttonStyle(.borderless).disabled(store.tools.busy)
                    }
                }
            }
        }
    }

    private func test() async {
        testResult = nil
        do {
            let result = try await store.tools.request("/api/messaging/platforms/" + Accounts.segment(platformID) + "/test", method: "POST")
            testResult = (true, result["message"].string.isEmpty ? "Connected." : result["message"].string)
        } catch { testResult = (false, error.localizedDescription) }
    }
}

/// Telegram QR/deep-link onboarding (messaging.py `/api/messaging/telegram/onboarding/*`).
private struct AccountsTelegramSetup: View {
    let store: AccountsMessagingStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var botName = "Hermes Agent"
    @State private var pairing: JSONValue = .null
    @State private var ready: JSONValue = .null
    @State private var status = "idle"
    @State private var message: String?

    var body: some View {
        NavigationStack {
            AppForm {
                if status == "idle" || status == "error" {
                    Section {
                        TextField("Name of bot", text: $botName)
                    } footer: { Text("Telegram opens to create the bot. Then come back here: Hermes recovers his token automatically.") }
                    Button("Open Telegram") { Task { await start() } }.disabled(botName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if status == "waiting" {
                    Section {
                        HStack { ProgressView(); Text("Waiting for Telegram…").foregroundStyle(.secondary) }
                        if let link = URL(string: pairing["deep_link"].string) { Button { openURL(link) } label: { Label("Reopen Telegram", systemImage: "paperplane") } }
                    } footer: { Text("Follow the steps in Telegram to create \(pairing["suggested_username"].string.isEmpty ? "the bot" : "@" + pairing["suggested_username"].string).") }
                }
                if status == "ready" {
                    Section {
                        Label("Bot \(ready["bot_username"].string.isEmpty ? "" : "@" + ready["bot_username"].string) ready", systemImage: "checkmark.circle").foregroundStyle(.green)
                        Button("Save and allow") { Task { await apply() } }.disabled(store.tools.busy)
                    } footer: { Text("Only your Telegram account (ID \(ready["owner_user_id"].displayText)) can talk to this bot. The gateway will then restart.") }
                }
                if status == "done" { Section { Label(message ?? "Telegram is configured.", systemImage: "checkmark.circle.fill").foregroundStyle(.green) } }
                if let message, status == "error" { Section { Text(message).foregroundStyle(AppTheme.accent) } }
                ToolFeedback(tools: store.tools)
            }.modernList().navigationTitle("Configure Telegram").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    AppToolbarItem(placement: .cancellationAction) {
                        Button(status == "done" ? "Completed" : "Cancel") { Task { await cancel(); dismiss() } }
                    }
                }
                .task(id: pairing["pairing_id"].string) { await poll() }
        }.presentationBackground(AppTheme.background)
    }

    private var pairingPath: String { "/api/messaging/telegram/onboarding/" + Accounts.segment(pairing["pairing_id"].string) }

    private func start() async {
        message = nil
        do {
            pairing = try await store.tools.request("/api/messaging/telegram/onboarding/start", method: "POST", body: ["bot_name": .string(botName)])
            status = "waiting"
            if let link = URL(string: pairing["deep_link"].string) { openURL(link) }
        } catch { status = "error"; message = error.localizedDescription }
    }

    private func poll() async {
        guard !pairing["pairing_id"].string.isEmpty else { return }
        while status == "waiting" {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            do {
                let result = try await store.tools.request(pairingPath)
                if result["status"].string == "ready" { ready = result; status = "ready" }
            } catch is CancellationError { return }
            catch { status = "error"; message = error.localizedDescription }
        }
    }

    private func apply() async {
        await store.tools.perform {
            let result = try await store.tools.request(pairingPath + "/apply", method: "POST",
                body: ["allowed_user_ids": [.string(ready["owner_user_id"].displayText)]])
            status = "done"
            message = result["needs_restart"].bool ? "Saved. Restart the email gateway to connect the bot." : "Telegram is configured and the gateway restarts."
        }
        await store.load()
    }

    private func cancel() async {
        guard ["waiting", "ready"].contains(status), !pairing["pairing_id"].string.isEmpty else { return }
        _ = try? await store.tools.request(pairingPath, method: "DELETE")
    }
}
