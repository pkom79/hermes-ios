import SwiftUI

/// « Fournisseurs — desktop providers-settings.tsx + custom-endpoints-settings.tsx.
/// Accounts: `/api/providers/oauth` (hermes_cli/web_routers/oauth.py); API keys: `/api/env`
/// (category `provider`); endpoints: `/api/providers/custom-endpoints` (config_env.py).
struct ProvidersSettingsView: View {
    let app: AppModel
    @State private var scope: String
    @State private var store: AccountsEnvStore
    @State private var oauth: [JSONValue] = []
    @State private var oauthLoaded = false
    @State private var endpoints: [JSONValue] = []
    @State private var current: JSONValue = [:]
    @State private var search = ""
    @State private var signingIn: JSONValue?
    @State private var disconnecting: JSONValue?
    @State private var editing: JSONValue?
    @State private var creating = false
    @State private var deleting: JSONValue?
    @State private var notice: String?

    init(app: AppModel, profile: String? = nil) {
        self.app = app
        let name = profile ?? app.profile
        _scope = State(initialValue: name)
        _store = State(initialValue: AccountsEnvStore(tools: NativeToolSession(app, profile: name)))
    }

    private var tools: NativeToolSession { store.tools }
    private var profileTitle: String { app.profiles.first { $0.name == scope }?.title ?? scope }

    /// Same grouping as the desktop `buildProviderKeyGroups`: by catalog provider label.
    private var groups: [(name: String, keys: [AccountsCredential])] {
        let rows = store.rows.values.filter { $0.category == "provider" }
        let grouped = Dictionary(grouping: rows) { row -> String in
            let label = row.providerLabel.trimmingCharacters(in: .whitespaces)
            if !label.isEmpty { return label }
            if !row.provider.isEmpty { return row.provider }
            return row.key.components(separatedBy: "_").first?.capitalized ?? row.key
        }
        return grouped.map { name, keys in
            (name: name, keys: keys.sorted { ($0.providerPrimary ? 0 : 1, $0.key) < ($1.providerPrimary ? 0 : 1, $1.key) })
        }.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.keys.contains { $0.key.localizedCaseInsensitiveContains(search) } }
            .sorted { ($0.keys.contains(where: \.isSet) ? 0 : 1, $0.name.lowercased()) < ($1.keys.contains(where: \.isSet) ? 0 : 1, $1.name.lowercased()) }
    }

    var body: some View {
        AppList {
            AppSearchSection(text: $search, prompt: "Search providers")
            if app.demo { AccountsDemoNotice() }
            AccountsScopeSection(app: app, profile: $scope,
                note: "Accounts, keys and endpoints for \(profileTitle), saved on your Hermes server.")
            ToolFeedback(tools: tools)
            if let notice { Section { Label(notice, systemImage: "checkmark.circle").foregroundStyle(.green) } }
            if search.isEmpty { accountsSection }
            keysSection
            if search.isEmpty { endpointsSection }
        }.modernList().navigationTitle("Providers").navigationBarTitleDisplayMode(.inline)
            .task(id: scope) { await reload() }
            .refreshable { await reload() }
            .sheet(item: Binding(get: { signingIn.map(AccountsIdentified.init) }, set: { signingIn = $0?.value })) { item in
                AccountsDeviceLogin(tools: tools, provider: item.value) { Task { await loadOAuth() } }
            }
            .sheet(isPresented: $creating) { AccountsEndpointForm(tools: tools, endpoint: nil) { response in apply(response) } }
            .sheet(item: Binding(get: { editing.map(AccountsIdentified.init) }, set: { editing = $0?.value })) { item in
                AccountsEndpointForm(tools: tools, endpoint: item.value) { response in apply(response) }
            }
            .appConfirm("Disconnect \(disconnecting?["name"].string ?? "")?", isPresented: Binding(get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } })) {
                Button("Disconnect", role: .destructive) {
                    guard let provider = disconnecting else { return }; disconnecting = nil
                    Task { await tools.perform {
                        _ = try await tools.request("/api/providers/oauth/" + Accounts.segment(provider["id"].string), method: "DELETE")
                        notice = "\(provider["name"].string) was deleted."
                        await loadOAuth()
                    } }
                }
            } message: { Text("The saved credentials for this account will be removed from \(profileTitle).") }
            .appConfirm("Delete \(deleting?["name"].string ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
                Button("Delete endpoint", role: .destructive) {
                    guard let endpoint = deleting else { return }; deleting = nil
                    Task { await tools.perform {
                        apply(try await tools.request("/api/providers/custom-endpoints/" + Accounts.segment(endpoint["id"].string), method: "DELETE"))
                    } }
                }
            } message: { Text("Its API key is deleted too.") }
    }

    // MARK: Accounts (OAuth)

    @ViewBuilder private var accountsSection: some View {
        Section {
            if !oauthLoaded && !app.demo {
                SkeletonRows(count: 3)
            } else if oauth.isEmpty {
                Text(app.demo ? "Nous Portal, ChatGPT/Codex, xAI…" : "No provider offers account sign-in.").font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(oauth, id: \.["id"].string) { provider in oauthRow(provider) }
        } header: { Text("Connect an account") } footer: {
            Text("Use a subscription instead of an API key. Some accounts can only be connected on the server.")
        }
    }

    private func oauthRow(_ provider: JSONValue) -> some View {
        let status = provider["status"]
        let connected = status["logged_in"].bool
        let flow = provider["flow"].string
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(provider["name"].string).font(.subheadline.weight(.medium))
                    AccountsStatusLabel(set: connected, text: oauthStatus(status))
                }
                Spacer(minLength: 8)
                if connected {
                    if provider["disconnectable"].bool {
                        Button("Disconnect") { disconnecting = provider }.font(.caption).buttonStyle(.borderless).disabled(tools.busy || app.demo)
                    }
                } else if flow == "device_code" {
                    Button("Connection") { notice = nil; signingIn = provider }.font(.caption.weight(.semibold)).buttonStyle(.borderless)
                        .disabled(app.demo)
                }
            }
            if !connected && flow != "device_code" && !provider["cli_command"].string.isEmpty {
                Text("Connect it on the server with").font(.caption).foregroundStyle(.secondary)
                AccountsCommandRow(command: provider["cli_command"].string)
            } else if connected, !provider["disconnect_hint"].string.isEmpty, !provider["disconnectable"].bool {
                Text(status["source"].string == "env_var" ? "Uses an API key. Remove it from the keys below." : "Disconnect it on the server.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4)
    }

    private func oauthStatus(_ status: JSONValue) -> String {
        guard status["logged_in"].bool else { return status["error"].string.isEmpty ? "Not connected" : "Error: \(status["error"].string)" }
        var parts = ["Connected"]
        if !status["source_label"].string.isEmpty { parts.append(status["source_label"].string) }
        if !status["token_preview"].string.isEmpty { parts.append("…" + status["token_preview"].string.suffix(4)) }
        return parts.joined(separator: " · ")
    }

    // MARK: API keys

    @ViewBuilder private var keysSection: some View {
        Section {
            if !store.loaded && store.loading { SkeletonRows(count: 4) }
            else if groups.isEmpty { Text(search.isEmpty ? "No API keys available." : "No providers match your search.").font(.subheadline).foregroundStyle(.secondary) }
            ForEach(groups, id: \.name) { group in
                if group.keys.count == 1, let only = group.keys.first {
                    NavigationLink { AccountsCredentialEditor(store: store, key: only.key, profileTitle: profileTitle, providerSetup: true) } label: { groupLabel(group.name, group.keys) }
                } else {
                    NavigationLink {
                        AppList {
                            ToolFeedback(tools: tools)
                            ForEach(group.keys) { key in
                                NavigationLink { AccountsCredentialEditor(store: store, key: key.key, profileTitle: profileTitle, providerSetup: true) } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(Accounts.suffix(key.key).capitalized(with: Locale(identifier: "en"))).font(.subheadline.weight(.medium))
                                        Text(key.key).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                                        AccountsStatusLabel(set: key.isSet, text: key.status)
                                    }.padding(.vertical, 3)
                                }
                            }
                        }.modernList().navigationTitle(group.name).navigationBarTitleDisplayMode(.inline)
                    } label: { groupLabel(group.name, group.keys) }
                }
            }
        } header: {
            Text("Do you have an API key?")
        } footer: {
            let total = groups.count, configured = groups.filter { $0.keys.contains(where: \.isSet) }.count
            if search.isEmpty && total > 0 { Text("\(configured) of \(total) providers configured.") }
        }
    }

    private func groupLabel(_ name: String, _ keys: [AccountsCredential]) -> some View {
        let set = keys.filter(\.isSet)
        return VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.subheadline.weight(.medium))
            AccountsStatusLabel(set: !set.isEmpty, text: set.isEmpty ? "Not set" : (set.first?.status ?? "Configured"))
        }.padding(.vertical, 3)
    }

    // MARK: Custom endpoints

    @ViewBuilder private var endpointsSection: some View {
        Section {
            if endpoints.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No custom endpoint").font(.subheadline.weight(.medium))
                    Text("Use any OpenAI-compatible server, such as vLLM, llama.cpp or Ollama.").font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 3)
            }
            ForEach(endpoints, id: \.["id"].string) { endpoint in
                Button { editing = endpoint } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(endpoint["name"].string).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                if endpoint["is_current"].bool {
                                    Text("Active").font(.caption2.weight(.semibold)).foregroundStyle(AppTheme.accent)
                                        .padding(.horizontal, 6).padding(.vertical, 2).background(AppTheme.accent.opacity(0.1), in: Capsule())
                                }
                            }
                            Text(endpoint["base_url"].string).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                            Text([endpoint["model"].string, endpoint["has_api_key"].bool ? "API key saved" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }.padding(.vertical, 3).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .swipeActions {
                        Button("Delete", role: .destructive) { deleting = endpoint }
                        if !endpoint["is_current"].bool { Button("Use") { activate(endpoint) }.tint(AppTheme.accent) }
                    }
            }
            Button { creating = true } label: { Label("New endpoint", systemImage: "plus") }.disabled(app.demo)
        } header: { Text("Custom endpoints") } footer: {
            if !current["provider"].string.isEmpty {
                Text("This agent uses \(current["model"].string) · \(current["provider"].string)")
            }
        }
    }

    private func activate(_ endpoint: JSONValue) {
        Task { await tools.perform {
            let result = try await tools.request("/api/providers/custom-endpoints/" + Accounts.segment(endpoint["id"].string) + "/activate", method: "POST")
            notice = "\(endpoint["name"].string) is now used (\(result["model"].string))."
            await loadEndpoints()
        } }
    }

    private func apply(_ response: JSONValue) {
        if case .array = response["endpoints"] { endpoints = response["endpoints"].array; current = response["current"] }
    }

    // MARK: Loading

    private func reload() async {
        if tools.profile != scope {
            store = AccountsEnvStore(tools: NativeToolSession(app, profile: scope))
            oauth = []; oauthLoaded = false; endpoints = []; current = [:]; notice = nil
        }
        await store.load()
        await loadOAuth()
        await loadEndpoints()
    }

    private func loadOAuth() async {
        if app.demo {
            oauth = [["id": "nous", "name": "Nous Portal", "flow": "device_code", "status": ["logged_in": true, "source_label": "Subscription"], "disconnectable": true],
                     ["id": "openai-codex", "name": "ChatGPT or Codex subscription", "flow": "device_code", "status": ["logged_in": false]],
                     ["id": "anthropic", "name": "Anthropic account", "flow": "external", "cli_command": "hermes auth add anthropic", "status": ["logged_in": false]]]
            return
        }
        do { oauth = try await tools.request("/api/providers/oauth")["providers"].array; oauthLoaded = true }
        catch is CancellationError { }
        catch { oauthLoaded = true; tools.error = error.localizedDescription }
    }

    private func loadEndpoints() async {
        if app.demo { return }
        do { apply(try await tools.request("/api/providers/custom-endpoints")) }
        catch is CancellationError { }
        catch { tools.error = error.localizedDescription }
    }
}

/// Device-code sign-in: start → show the code → open the provider page → poll until approved.
private struct AccountsDeviceLogin: View {
    let tools: NativeToolSession
    let provider: JSONValue
    var finished: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var session: JSONValue = .null
    @State private var status = "starting"
    @State private var message: String?
    @State private var copied = false

    var body: some View {
        NavigationStack {
            AppForm {
                Section {
                    Text(provider["name"].string).font(.headline)
                    switch status {
                    case "starting": HStack { ProgressView(); Text("Starting…").foregroundStyle(.secondary) }
                    case "pending": HStack { ProgressView(); Text("Waiting for you in the browser…").foregroundStyle(.secondary) }
                    case "approved": Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    default: Label(message ?? "Couldn’t connect.", systemImage: "exclamationmark.circle").foregroundStyle(AppTheme.accent)
                    }
                }
                if !session["user_code"].string.isEmpty && status != "approved" {
                    Section {
                        HStack {
                            Text(session["user_code"].string).font(.system(.title2, design: .monospaced).weight(.semibold)).textSelection(.enabled)
                            Spacer()
                            Button { UIPasteboard.general.string = session["user_code"].string; copied = true } label: {
                                Label(copied ? "Copied" : "Copy code", systemImage: copied ? "checkmark" : "doc.on.doc")
                            }.buttonStyle(.borderless)
                        }
                        if let url = URL(string: session["verification_url"].string) {
                            Button { openURL(url) } label: { Label("Open the verification page", systemImage: "safari") }
                        }
                    } header: { Text("Enter this code if asked") } footer: {
                        Text("Sign in with Safari, then come back here. Hermes connects the account once you allow it.")
                    }
                }
                if status == "error" || status == "expired" {
                    Button("Try again") { Task { await start() } }
                }
            }.modernList().navigationTitle("Connect an account").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    AppToolbarItem(placement: .cancellationAction) {
                        Button(status == "approved" ? "Completed" : "Cancel") { Task { await cancel(); dismiss() } }
                    }
                }
                .task { await start() }
                .task(id: session["session_id"].string) { await poll() }
        }.presentationBackground(AppTheme.background).interactiveDismissDisabled(status == "pending")
    }

    private var providerID: String { Accounts.segment(provider["id"].string) }

    private func start() async {
        status = "starting"; message = nil; copied = false
        do {
            session = try await tools.request("/api/providers/oauth/\(providerID)/start", method: "POST", body: [:])
            status = "pending"
            if let url = URL(string: session["verification_url"].string) { openURL(url) }
        } catch {
            status = "error"
            message = (error as? RPCFailure)?.code == 401
                ? "Connect this account from the Hermes desktop app or the command line."
                : error.localizedDescription
        }
    }

    private func poll() async {
        let id = session["session_id"].string
        guard !id.isEmpty else { return }
        let interval = max(2, session["poll_interval"].int)
        while status == "pending" {
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            do {
                let result = try await tools.request("/api/providers/oauth/\(providerID)/poll/\(Accounts.segment(id))")
                let next = result["status"].string
                if next != "pending" {
                    status = next == "approved" ? "approved" : (next == "expired" ? "expired" : "error")
                    message = result["error_message"].string.isEmpty ? (next == "expired" ? "This took too long. Try again." : nil) : result["error_message"].string
                    if next == "approved" { finished() }
                }
            } catch is CancellationError { return }
            catch { status = "error"; message = error.localizedDescription }
        }
    }

    private func cancel() async {
        let id = session["session_id"].string
        guard status == "pending", !id.isEmpty else { return }
        status = "cancelled"
        _ = try? await tools.request("/api/providers/oauth/sessions/\(Accounts.segment(id))", method: "DELETE")
    }
}

/// Add or edit an OpenAI-compatible endpoint (desktop custom-endpoints-settings.tsx).
private struct AccountsEndpointForm: View {
    let tools: NativeToolSession
    let endpoint: JSONValue?
    var saved: (JSONValue) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var baseURL = ""
    @State private var model = ""
    @State private var apiKey = ""
    @State private var clearKey = false
    @State private var apiMode = ""
    @State private var context = ""
    @State private var discover = true
    @State private var makeDefault = false
    @State private var models: [String] = []
    @State private var details: JSONValue = .null
    @State private var probe: (ok: Bool, text: String)?

    private var hasKey: Bool { endpoint?["has_api_key"].bool == true }
    private var payload: [String: JSONValue] {
        var body: [String: JSONValue] = ["id": .string(endpoint?["id"].string ?? ""), "name": .string(name.trimmingCharacters(in: .whitespaces)),
            "base_url": .string(baseURL.trimmingCharacters(in: .whitespaces)), "model": .string(model.trimmingCharacters(in: .whitespaces)),
            "api_mode": .string(apiMode), "discover_models": .bool(discover), "make_default": .bool(makeDefault)]
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { body["api_key"] = .string(key) } else if clearKey { body["api_key"] = "" }
        if let length = Int(context), length > 0 { body["context_length"] = .number(Double(length)) }
        if !models.isEmpty { body["models"] = .array(models.map(JSONValue.string)) }
        if case .array = details { body["model_details"] = details }
        return body
    }
    private var valid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && !model.trimmingCharacters(in: .whitespaces).isEmpty
            && URL(string: baseURL.trimmingCharacters(in: .whitespaces)).map { ["http", "https"].contains($0.scheme ?? "") && $0.host != nil } == true
    }

    var body: some View {
        NavigationStack {
            AppForm {
                Section {
                    TextField("Name (for example My server)", text: $name)
                    TextField("Endpoint URL", text: $baseURL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if models.isEmpty {
                        TextField("Default model", text: $model).textInputAutocapitalization(.never).autocorrectionDisabled()
                    } else {
                        AppPicker(title: "Default model", selection: $model,
                                  options: (models.contains(model) ? [] : [(value: model, label: model.isEmpty ? "Choose" : model)]) + models.map { (value: $0, label: $0) })
                    }
                }
                Section {
                    SecureField(hasKey ? "Leave blank to keep the current key" : "API key (optional)", text: $apiKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if hasKey { Toggle("Remove saved key", isOn: $clearKey).disabled(!apiKey.isEmpty) }
                } header: { Text("API key") } footer: { Text("The key is saved on the server and never sent back to the app.") }
                Section {
                    AppPicker(title: "API mode", selection: $apiMode, options: [
                        (value: "", label: "Auto-detect"), (value: "chat_completions", label: "Chat Completions"),
                        (value: "codex_responses", label: "Responses (Codex)"), (value: "anthropic_messages", label: "Anthropic Messages")])
                    TextField("Context (automatic)", text: $context).keyboardType(.numberPad)
                    Toggle("Find its models", isOn: $discover)
                    Toggle("Use for new chats", isOn: $makeDefault)
                }
                Section {
                    Button { Task { await test() } } label: { Label("Test", systemImage: "antenna.radiowaves.left.and.right") }
                        .disabled(baseURL.isEmpty || tools.busy)
                    if let probe { Label(probe.text, systemImage: probe.ok ? "checkmark.circle" : "exclamationmark.triangle").font(.subheadline).foregroundStyle(probe.ok ? .green : .orange) }
                }
                ToolFeedback(tools: tools)
            }.modernList().navigationTitle(endpoint == nil ? "Add an endpoint" : "Edit endpoint").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    AppToolbarItem(placement: .cancellationAction) { Button("Cancel") { apiKey = ""; dismiss() } }
                    AppToolbarItem(placement: .confirmationAction) {
                        Button("Save") { Task { await save() } }.disabled(!valid || tools.busy || tools.app.demo)
                    }
                }
                .task {
                    guard let endpoint else { return }
                    name = endpoint["name"].string; baseURL = endpoint["base_url"].string; model = endpoint["model"].string
                    apiMode = endpoint["api_mode"].string; discover = endpoint["discover_models"].isNull ? true : endpoint["discover_models"].bool
                    context = endpoint["context_length"].int > 0 ? String(endpoint["context_length"].int) : ""
                    models = endpoint["models"].array.map(\.string).filter { !$0.isEmpty }
                }
        }.presentationBackground(AppTheme.background)
    }

    private func test() async {
        probe = nil
        do {
            let result = try await tools.request("/api/providers/custom-endpoints/validate", method: "POST", body: .object(payload))
            let found = result["models"].array.map(\.string).filter { !$0.isEmpty }
            if !found.isEmpty { models = found; details = result["model_details"]; if model.isEmpty { model = found[0] } }
            probe = (true, found.isEmpty ? "It works." : "It works. \(found.count) model\(found.count == 1 ? "" : "s") found.")
        } catch {
            probe = (false, error.localizedDescription)
        }
    }

    private func save() async {
        await tools.perform {
            let response = try await tools.request("/api/providers/custom-endpoints", method: "POST", body: .object(payload))
            apiKey = ""
            saved(response); dismiss()
        }
    }
}
