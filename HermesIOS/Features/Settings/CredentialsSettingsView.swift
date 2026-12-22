import SwiftUI

/// « Clés et identifiants — the desktop Keys page (tools, settings, custom keys) plus a voice
/// group that puts ElevenLabs first. Values live in the profile's .env on the server
/// (`GET/PUT/DELETE /api/env`, hermes_cli/web_routers/config_env.py).
struct CredentialsSettingsView: View {
    let app: AppModel
    @State private var scope: String
    @State private var store: AccountsEnvStore
    @State private var search = ""
    @State private var showAdvanced = false
    @State private var adding = false
    @State private var ttsProvider = ""
    @State private var sttProvider = ""
    @State private var voiceNotice: String?

    init(app: AppModel, profile: String? = nil) {
        self.app = app
        let name = profile ?? app.profile
        _scope = State(initialValue: name)
        _store = State(initialValue: AccountsEnvStore(tools: NativeToolSession(app, profile: name)))
    }

    private static let voiceKeys = ["ELEVENLABS_API_KEY", "VOICE_TOOLS_OPENAI_KEY", "OPENAI_API_KEY", "GROQ_API_KEY",
                                    "MISTRAL_API_KEY", "XAI_API_KEY", "DEEPINFRA_API_KEY", "MINIMAX_API_KEY", "PORCUPINE_ACCESS_KEY"]
    private var profileTitle: String { app.profiles.first { $0.name == scope }?.title ?? scope }
    private var visible: [AccountsCredential] {
        store.rows.values.filter { !$0.channelManaged && (showAdvanced || !$0.advanced || $0.isSet) }.sorted { $0.key < $1.key }
    }
    private func rows(_ categories: Set<String>) -> [AccountsCredential] {
        visible.filter { categories.contains($0.category) && !Self.voiceKeys.contains($0.key) }
    }
    private var voiceRows: [AccountsCredential] {
        Self.voiceKeys.dropFirst().compactMap { store.rows[$0] }
    }
    private var otherRows: [AccountsCredential] {
        visible.filter { !["provider", "tool", "setting", "messaging", "custom"].contains($0.category) && !Self.voiceKeys.contains($0.key) }
    }
    private var providerRows: [AccountsCredential] { store.rows.values.filter { $0.category == "provider" } }
    private var searchResults: [AccountsCredential] {
        store.rows.values.filter { !$0.channelManaged && "\($0.key) \($0.title) \($0.detail)".localizedCaseInsensitiveContains(search) }
            .sorted { $0.key < $1.key }
    }
    private var eleven: AccountsCredential? { store.rows["ELEVENLABS_API_KEY"] }

    var body: some View {
        AppList {
            AppSearchSection(text: $search, prompt: "Find a key")
            if app.demo { AccountsDemoNotice() }
            AccountsScopeSection(app: app, profile: $scope, note: Accounts.scopeNote(profileTitle))
            ToolFeedback(tools: store.tools)
            if !store.loaded && store.loading {
                SkeletonRows(count: 5, avatar: false)
            } else if !search.isEmpty {
                Section("Results") {
                    if searchResults.isEmpty { ContentUnavailableView.search(text: search) }
                    ForEach(searchResults) { credentialLink($0) }
                }
            } else if store.loaded {
                voiceSection
                Section {
                    NavigationLink { ProvidersSettingsView(app: app, profile: scope) } label: {
                        row(symbol: "cpu", title: "Model providers",
                            detail: "\(providerRows.filter(\.isSet).count) keys configured · Accounts, keys and endpoints")
                    }
                } header: { Text("LLM providers") }
                credentialSection("Tools and search", rows(["tool"]), empty: "Nothing configured in this category at the moment.")
                credentialSection("Server settings", rows(["setting", "messaging"]), empty: nil)
                Section {
                    NavigationLink { MessagingSettingsView(app: app, profile: scope) } label: {
                        row(symbol: "bubble.left.and.text.bubble.right", title: "Messaging",
                            detail: "Telegram's chips, Discord, Slack… manage with their platform")
                    }
                }
                Section {
                    ForEach(rows(["custom"])) { credentialLink($0) }
                    Button { adding = true } label: { Label("Add Custom Key", systemImage: "plus") }
                        .disabled(app.demo)
                } header: { Text("Custom Keys") } footer: {
                    Text("Arbitrary environment variables that Hermes does not recognize. Use them for skills, MCP servers or your own tools.")
                }
                if !otherRows.isEmpty { credentialSection("Other", otherRows, empty: nil) }
                Section {
                    Toggle("Show Advanced Options", isOn: $showAdvanced)
                } footer: { Text("Changes are saved immediately. Active sessions automatically recover the new keys.") }
            }
        }.modernList().navigationTitle("Keys and credentials").navigationBarTitleDisplayMode(.inline)
            .task(id: scope) { await reload() }
            .refreshable { await reload() }
            .sheet(isPresented: $adding) {
                AccountsCustomKeySheet(store: store, profileTitle: profileTitle)
            }
    }

    @ViewBuilder private var voiceSection: some View {
        Section {
            NavigationLink {
                AccountsCredentialEditor(store: store, key: "ELEVENLABS_API_KEY", profileTitle: profileTitle,
                                         followUp: elevenFollowUp) { Task { await loadVoiceConfig() } }
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Image(systemName: "waveform").font(.system(size: 20, weight: .medium)).foregroundStyle(AppTheme.accent)
                            .frame(width: 36, height: 36).background(AppTheme.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 11))
                        VStack(alignment: .leading, spacing: 3) {
                            Text("ElevenLabs").font(.headline)
                            AccountsStatusLabel(set: eleven?.isSet == true, text: eleven?.status ?? "Undefined")
                        }
                    }
                    Text("Enables the voice ElevenLabs streaming (synthesis) and the transcription in real time Scribe. The key remains on your Hermes server.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 6)
            }.accessibilityIdentifier("credential-elevenlabs")
            if eleven?.isSet == true, ttsProvider != "elevenlabs" || sttProvider != "elevenlabs" {
                Button { voiceNotice = nil; offerVoice = true } label: {
                    Label("Use ElevenLabs for voice", systemImage: "speaker.wave.2")
                }.disabled(store.tools.busy || app.demo)
            }
            ForEach(voiceRows) { credentialLink($0) }
        } header: { Text("Voice and audio") } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Voice Synthesis: \(providerName(ttsProvider, fallback: "default")) · Transcript: \(providerName(sttProvider, fallback: "auto-detect"))")
                if let voiceNotice { Text(voiceNotice).foregroundStyle(AppTheme.accent) }
                Text("OpenAI and xAI share the key of their model provider.")
            }
        }
        .appConfirm("Use ElevenLabs for the voice of \(profileTitle)?", isPresented: $offerVoice) {
            ForEach(Array(elevenFollowUp.actions.enumerated()), id: \.offset) { _, action in
                Button(action.label) {
                    Task {
                        var ok = false
                        await store.tools.perform { try await action.run(); ok = true }
                        if ok { voiceNotice = action.done }
                    }
                }
            }
        } message: { Text(elevenFollowUp.message) }
    }
    @State private var offerVoice = false

    /// PUT /api/config — `tts.provider` / `stt.provider` (hermes_cli/config_defaults.py `tts`, `stt`).
    private var elevenFollowUp: AccountsFollowUp {
        let tools = store.tools
        let refresh: @MainActor () async -> Void = { await loadVoiceConfig() }
        return AccountsFollowUp(
            title: "Make ElevenLabs the voice of \(profileTitle)?",
            message: "Hermes will use ElevenLabs to read his answers. You can also entrust him with the transcription (Scribe). This choice is recorded in the configuration of this agent.",
            actions: [
                .init(label: "Voice", done: "ElevenLabs is now the voice of this agent.") {
                    _ = try await tools.request("/api/config", method: "PUT", body: ["config": ["tts": ["provider": "elevenlabs"]]])
                    await refresh()
                },
                .init(label: "Voice and transcription", done: "ElevenLabs now manages voice and transcription.") {
                    _ = try await tools.request("/api/config", method: "PUT",
                        body: ["config": ["tts": ["provider": "elevenlabs"], "stt": ["provider": "elevenlabs"]]])
                    await refresh()
                }
            ])
    }

    private func credentialSection(_ title: String, _ items: [AccountsCredential], empty: String?) -> some View {
        Section(title) {
            if items.isEmpty, let empty { Text(empty).font(.subheadline).foregroundStyle(.secondary) }
            ForEach(items) { credentialLink($0) }
        }
    }

    private func credentialLink(_ credential: AccountsCredential) -> some View {
        NavigationLink {
            AccountsCredentialEditor(store: store, key: credential.key, profileTitle: profileTitle,
                                     providerSetup: credential.category == "provider",
                                     followUp: credential.key == "ELEVENLABS_API_KEY" ? elevenFollowUp : nil)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(credential.title).font(.subheadline.weight(.medium))
                if credential.title != credential.key {
                    Text(credential.key).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                }
                AccountsStatusLabel(set: credential.isSet, text: credential.status)
            }.padding(.vertical, 3)
        }.accessibilityIdentifier("credential-" + credential.key)
    }

    private func row(symbol: String, title: String, detail: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(AppTheme.accent).frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 5)
    }

    private func providerName(_ value: String, fallback: String) -> String {
        value.isEmpty ? fallback : (["elevenlabs": "ElevenLabs", "openai": "OpenAI", "edge": "Edge (free)", "xai": "xAI", "mistral": "Mistral",
                                     "groq": "Groq", "local": "Locale", "gemini": "Gemini", "minimax": "MiniMax", "deepinfra": "DeepInfra"][value] ?? value)
    }

    private func reload() async {
        if store.tools.profile != scope {
            store = AccountsEnvStore(tools: NativeToolSession(app, profile: scope))
            ttsProvider = ""; sttProvider = ""; voiceNotice = nil
        }
        await store.load()
        await loadVoiceConfig()
    }

    private func loadVoiceConfig() async {
        if app.demo { ttsProvider = "edge"; return }
        guard let config = try? await store.tools.request("/api/config") else { return }
        ttsProvider = config["tts"]["provider"].string
        sttProvider = config["stt"]["provider"].string
    }
}

/// « Ajouter une clé personnalisée — any valid env name, written like any other key.
private struct AccountsCustomKeySheet: View {
    let store: AccountsEnvStore
    let profileTitle: String
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var value = ""
    private var valid: Bool { Accounts.validEnvName(name) }
    var body: some View {
        NavigationStack {
            AppForm {
                Section {
                    TextField("p. ex. MY_SERVICE_API_KEY", text: $name).textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .font(.body.monospaced())
                } header: { Text("Variable name") } footer: {
                    if !name.isEmpty && !valid {
                        Text("Use only letters, numbers and emphasis strokes (must start with a letter or emphasis stroke).")
                            .foregroundStyle(AppTheme.accent)
                    }
                }
                Section {
                    SecureField("Value", text: $value).textInputAutocapitalization(.never).autocorrectionDisabled()
                } footer: { Text("Saved in .env of \(profileTitle) on the server, never on this iPhone.") }
                ToolFeedback(tools: store.tools)
            }.modernList().navigationTitle("Custom Key").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    AppToolbarItem(placement: .cancellationAction) { Button("Cancel") { value = ""; dismiss() } }
                    AppToolbarItem(placement: .confirmationAction) {
                        Button("Add") {
                            Task { if await store.save(name, value: value) { value = ""; dismiss() } }
                        }.disabled(!valid || value.trimmingCharacters(in: .whitespaces).isEmpty || store.tools.busy)
                    }
                }
        }.presentationBackground(AppTheme.background)
    }
}
