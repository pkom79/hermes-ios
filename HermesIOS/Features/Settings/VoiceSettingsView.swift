import AVFoundation
import SwiftUI

private func providerSpecific(_ key: String) -> String? {
    let parts = key.split(separator: ".").map(String.init)
    guard parts.count >= 3, ["stt", "tts"].contains(parts[0]) else { return nil }
    let known = Set(SettingsCatalog.sttProviders + SettingsCatalog.ttsProviders + ["deepinfra"])
    return known.contains(parts[1]) ? parts[1] : nil
}

// MARK: Conversation

struct VoiceConversationSettingsView: View {
    let store: AgentConfigStore
    @State private var live: JSONValue = .null
    private static let listening = ["voice.silence_duration", "voice.silence_threshold", "voice.barge_in", "voice.barge_in_grace_seconds",
                                    "voice.barge_in_threshold_multiplier", "voice.stop_phrases", "voice.max_recording_seconds"]
    private static let modes: [(id: String, title: String, detail: String)] = [
        ("chained", "Chained", "Voice recognition transcribes your voice, Hermes responds, then the voice synthesis reads the answer, with the providers chosen in Voice recognition and Voice synthesis."),
        ("gpt-live", "GPT-Live", "GPT-Live lets you talk and listen at the same time. OpenAI handles voice and passes requests to Hermes. Voice requires an OpenAI key and costs $0.05 per minute.")
    ]
    private var mode: String { store.value("voice.voice_chat_mode").string.isEmpty ? "chained" : store.value("voice.voice_chat_mode").string }
    private var pageKeys: [String] { store.keys(on: "voice.conversation") }

    var body: some View {
        AppList {
            SettingsFeedback(store: store)
            if store.fields["voice.voice_chat_mode"] != nil {
                Section {
                    ForEach(Self.modes, id: \.id) { option in
                        Button { Task { await store.save("voice.voice_chat_mode", .string(option.id)) } } label: {
                            RadioRow(title: option.title, detail: option.detail, selected: mode == option.id)
                        }.buttonStyle(.plain).accessibilityAddTraits(mode == option.id ? .isSelected : [])
                            .accessibilityIdentifier("voice-mode-" + option.id)
                    }
                    if mode == "gpt-live", !live.isNull {
                        CredentialStatusRow(store: store, configured: live["available"].bool,
                                            configuredText: "OpenAI key available on the server",
                                            missingText: "No OpenAI key: GPT-Live can't start.")
                    }
                } header: { Text("Conversation Mode") }
            }
            if mode == "gpt-live" {
                let liveKeys = pageKeys.filter { $0.hasPrefix("voice.gpt_live.") }
                if !liveKeys.isEmpty { Section("GPT-Live") { ConfigFieldRows(store: store, keys: liveKeys) } }
            }
            Section {
                ConfigFieldRows(store: store, keys: Self.listening)
            } header: { Text("Listening and interruptions") } footer: {
                Text("These settings decide when Hermes thinks you're done talking, and how you can cut off her speech.")
            }
            let others = pageKeys.filter { $0 != "voice.voice_chat_mode" && !$0.hasPrefix("voice.gpt_live.") && !Self.listening.contains($0) }
            if !others.isEmpty { Section("Other settings") { ConfigFieldRows(store: store, keys: others) } }
        }.modernList().navigationTitle("Voice conversation").navigationBarTitleDisplayMode(.inline)
            .task { await loadStatus() }
            .onChange(of: mode) { Task { await loadStatus() } }
    }

    private func loadStatus() async { live = (try? await store.fetch("/api/audio/voice-live/status")) ?? .null }
}

// MARK: Transcription

struct TranscriptionSettingsView: View {
    let store: AgentConfigStore
    private var provider: String { store.value("stt.provider").string.isEmpty ? "local" : store.value("stt.provider").string }
    private var providers: [String] {
        let declared = store.schema("stt.provider")["options"].array.map(\.displayText)
        return SettingsCatalog.options(for: "stt.provider", base: declared.isEmpty ? SettingsCatalog.sttProviders : declared, current: provider, config: store.config)
    }
    private var pageKeys: [String] { store.keys(on: "voice.transcription") }

    var body: some View {
        AppList {
            SettingsFeedback(store: store)
            Section { ConfigFieldRows(store: store, keys: ["stt.enabled"]) }
            if store.value("stt.enabled") != false {
                Section {
                    VoiceProviderPicker(store: store, key: "stt.provider", providers: providers) { name in
                        SettingsCatalog.liveTranscriptionProviders.contains(name) ? "Live" : nil
                    }
                } header: { Text("Provider") } footer: {
                    Text("Live: the text will appear while you are talking. Keyless providers will run on the Hermes server.")
                }
                if store.fields["stt.streaming"] != nil {
                    Section {
                        ConfigFieldRow(store: store, key: "stt.streaming")
                        if store.value("stt.streaming").bool && !SettingsCatalog.liveTranscriptionProviders.contains(provider) {
                            Label("\(SettingsCatalog.optionLabel(provider, key: "stt.provider")) does not propose a live session: Hermes will transcribe the full recording.", systemImage: "info.circle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if provider == "openai" { ConfigFieldRows(store: store, keys: ["stt.openai.streaming_model"]) }
                    } header: { Text("On-line transcript") }
                }
                let specific = pageKeys.filter { providerSpecific($0) == provider && $0 != "stt.openai.streaming_model" }
                if !specific.isEmpty {
                    Section("Settings \(SettingsCatalog.optionLabel(provider, key: "stt.provider"))") { ConfigFieldRows(store: store, keys: specific) }
                }
                let general = pageKeys.filter { providerSpecific($0) == nil && !["stt.enabled", "stt.provider", "stt.streaming"].contains($0) }
                if !general.isEmpty { Section("General") { ConfigFieldRows(store: store, keys: general) } }
            }
        }.modernList().navigationTitle("Voice recognition").navigationBarTitleDisplayMode(.inline)
            .task { await store.loadCredentials() }
    }
}

// MARK: Speech

struct SpeechSettingsView: View {
    let store: AgentConfigStore
    @State private var voices: JSONValue = .null
    private var provider: String { store.value("tts.provider").string.isEmpty ? "edge" : store.value("tts.provider").string }
    private var providers: [String] {
        let declared = store.schema("tts.provider")["options"].array.map(\.displayText)
        return SettingsCatalog.options(for: "tts.provider", base: declared.isEmpty ? SettingsCatalog.ttsProviders : declared, current: provider, config: store.config)
    }
    private var pageKeys: [String] { store.keys(on: "voice.speech") }

    var body: some View {
        AppList {
            SettingsFeedback(store: store)
            Section { ConfigFieldRows(store: store, keys: ["voice.auto_tts"]) }
            Section {
                VoiceProviderPicker(store: store, key: "tts.provider", providers: providers) { name in
                    SettingsCatalog.streamingSpeechProviders.contains(name) ? "Streaming" : "By sentence"
                }
            } header: { Text("Provider") } footer: {
                Text("Streaming plays audio as it arrives. By sentence waits for a complete sentence before reading it aloud.")
            }
            let specific = pageKeys.filter { providerSpecific($0) == SettingsCatalog.settingsSection(provider) }
            if !specific.isEmpty {
                Section {
                    ForEach(specific, id: \.self) { key in
                        if key == "tts.elevenlabs.voice_id" { elevenLabsVoice }
                        else if key == "tts.gemini.voice" { ConfigFieldRow(store: store, key: key, options: Self.geminiVoices) }
                        else if key == "tts.gemini.model" { ConfigFieldRow(store: store, key: key, options: Self.geminiModels) }
                        else { ConfigFieldRow(store: store, key: key) }
                    }
                } header: { Text("Settings \(SettingsCatalog.optionLabel(provider, key: "tts.provider"))") } footer: {
                    if provider == "gemini-voix" {
                        Text("Enter a Voice Design name from AI Studio, a voice_… ID, or a built-in voice. Recommended model: gemini-3.8-flash-lite-tts. Requires the gemini-voix server plugin and GEMINI_API_KEY in this profile.")
                    } else if provider == "elevenlabs", !voices.isNull, !voices["available"].bool {
                        Text(voices["error"].string == "unauthorized"
                             ? "The ElevenLabs key has been refused: the voices of your account cannot be listed."
                             : "Add the ElevenLabs key to Keys and credentials to choose from the voices of your account.")
                    }
                }
            }
            VoiceSampleSection(store: store)
            let general = pageKeys.filter { providerSpecific($0) == nil && !["voice.auto_tts", "tts.provider"].contains($0) }
            if !general.isEmpty { Section("General") { ConfigFieldRows(store: store, keys: general) } }
        }.modernList().navigationTitle("Voice synthesis").navigationBarTitleDisplayMode(.inline)
            .task { await store.loadCredentials(); await loadVoices() }
            .onChange(of: provider) { Task { await loadVoices() } }
    }

    /// Gemini's 30 prebuilt voices speak every supported language; regional accents need a
    /// voice from Google's extended library (any name can still be typed in « Autre valeur »).
    static let geminiVoices = ["Zephyr", "Puck", "Charon", "Kore", "Fenrir", "Leda", "Orus", "Aoede", "Callirrhoe", "Autonoe",
        "Enceladus", "Iapetus", "Umbriel", "Algieba", "Despina", "Erinome", "Algenib", "Rasalgethi", "Laomedeia", "Achernar",
        "Alnilam", "Schedar", "Gacrux", "Pulcherrima", "Achird", "Zubenelgenubi", "Vindemiatrix", "Sadachbia", "Sadaltager", "Sulafat"]
    static let geminiModels = ["gemini-3.8-flash-tts", "gemini-3.8-flash-lite-tts", "gemini-3.1-flash-tts-preview", "gemini-2.5-flash-preview-tts"]

    @ViewBuilder private var elevenLabsVoice: some View {
        let list = voices["voices"].array
        if voices["available"].bool, !list.isEmpty {
            ConfigFieldRow(store: store, key: "tts.elevenlabs.voice_id",
                           options: list.map { $0["voice_id"].string },
                           optionLabels: Dictionary(list.map { ($0["voice_id"].string, $0["label"].string) }, uniquingKeysWith: { first, _ in first }))
        } else {
            ConfigFieldRow(store: store, key: "tts.elevenlabs.voice_id")
        }
    }

    private func loadVoices() async {
        guard provider == "elevenlabs" else { return }
        do { voices = try await store.fetch("/api/audio/elevenlabs/voices") }
        catch is CancellationError {}
        catch { voices = ["available": false, "voices": [], "error": "unavailable"] }
    }
}

// MARK: Shared pieces

struct RadioRow: View {
    let title: String
    var detail: String?
    var badge: String?
    var status: String?
    var statusOK = true
    let selected: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                    if let badge {
                        Text(badge).font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(AppTheme.accent.opacity(0.12), in: Capsule()).foregroundStyle(AppTheme.accent)
                    }
                }
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                if let status { Text(status).font(.caption2).foregroundStyle(statusOK ? Color.secondary : AppTheme.accent) }
            }
            Spacer(minLength: 0)
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? AppTheme.accent : .secondary).font(.title3).accessibilityHidden(true)
        }.padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .accessibilityElement(children: .combine)
    }
}

/// Provider choice with its streaming badge and whether its key exists on the server.
struct VoiceProviderPicker: View {
    let store: AgentConfigStore
    let key: String
    let providers: [String]
    var badge: (String) -> String?
    private var selected: String { store.value(key).string.isEmpty ? (key == "tts.provider" ? "edge" : "local") : store.value(key).string }

    var body: some View {
        ForEach(providers, id: \.self) { name in
            let credential = store.hasCredential(for: name)
            Button { Task { await store.save(key, .string(name)) } } label: {
                RadioRow(title: SettingsCatalog.optionLabel(name, key: key), badge: badge(name), status: status(name, credential),
                         statusOK: credential != false, selected: selected == name)
            }.buttonStyle(.plain).disabled(store.saving.contains(key))
                .accessibilityAddTraits(selected == name ? .isSelected : [])
                .accessibilityIdentifier("\(key)-\(name)")
        }
        if store.hasCredential(for: selected) == false {
            CredentialStatusRow(store: store, configured: false, configuredText: "",
                                missingText: "Key \(SettingsCatalog.voiceKeyNames(selected).last ?? "") missing on the server.")
        }
    }

    private func status(_ name: String, _ credential: Bool?) -> String? {
        if SettingsCatalog.keylessVoiceProviders.contains(name) { return "On the server, no key" }
        switch credential {
        case true: return "Key configured"
        case false: return "Missing key"
        default: return nil
        }
    }
}

/// Key status without ever showing the key, with a way to add it.
struct CredentialStatusRow: View {
    let store: AgentConfigStore
    let configured: Bool
    let configuredText: String
    let missingText: String
    var body: some View {
        if configured {
            Label(configuredText, systemImage: "checkmark.seal").font(.caption).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Label(missingText, systemImage: "key").font(.caption).foregroundStyle(AppTheme.accent)
                NavigationLink { CredentialsSettingsView(app: store.app, profile: store.profile) } label: {
                    Text("Add key to Keys and credentials").font(.caption.weight(.medium))
                }
            }
        }
    }
}


/// Speaks a sample through the agent's own configured provider and voice (`POST /api/audio/speak`),
/// so a voice can be auditioned from the phone before a call. Billed like any spoken reply.
private struct VoiceSampleSection: View {
    let store: AgentConfigStore
    @State private var text = "Hello, I'm your agent, tell me what I can do for you today."
    @State private var busy = false
    @State private var failure: String?
    @State private var player: AVAudioPlayer?

    var body: some View {
        Section {
            TextField("Phrase to read", text: $text, axis: .vertical).lineLimit(1...4)
            Button {
                Task { await play() }
            } label: {
                HStack {
                    Label(busy ? "Speaking…" : "Test voice", systemImage: "play.circle")
                    if busy { Spacer(); ProgressView() }
                }
            }.disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.app.demo)
                .accessibilityIdentifier("voice-sample")
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
        } header: { Text("Try") } footer: {
            Text("Read the sentence with the provider and the recorded voice for this agent. First record a change of voice to hear it.")
        }
    }

    private func play() async {
        busy = true; failure = nil
        defer { busy = false }
        do {
            let result = try await store.tools.request("/api/audio/speak", method: "POST", body: ["text": .string(text)])
            let url = result["data_url"].string
            guard let comma = url.firstIndex(of: ","), let audio = Data(base64Encoded: String(url[url.index(after: comma)...])) else {
                throw RPCFailure("Hermes didn't send back audio.")
            }
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            let sample = try AVAudioPlayer(data: audio)
            player = sample
            sample.play()
        } catch is CancellationError {
        } catch { failure = error.localizedDescription }
    }
}
