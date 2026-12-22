import Foundation

/// One settings page: the same field grouping as Hermes Desktop (`config-subpages.ts`),
/// widened with prefixes so every server field lands on a page.
struct SettingsPage: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let symbol: String
    let summary: String
    let fields: [String]
    let prefixes: [String]
}

struct SettingsSection: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let symbol: String
    let summary: String
    let pages: [SettingsPage]
}

/// How a configuration field is edited on the phone.
enum ConfigFieldKind: Equatable, Sendable {
    case toggle
    /// Closed list, or suggestions for a free-input value (voice and model names).
    case choice(options: [String], freeInput: Bool, searchable: Bool)
    case number
    case text(long: Bool)
    /// Declared without a usable default (`null`): numbers, booleans and text are all accepted.
    case loose
    case stringList
    case structured(isArray: Bool)
    /// Credentials are never displayed; they can only be replaced or cleared.
    case secret
}

/// One `fallback_providers` entry. Extra routing keys (base_url, key_env…) ride along untouched.
struct FallbackRoute: Equatable, Sendable {
    var provider: String
    var model: String
    var extra: [String: JSONValue] = [:]

    init(provider: String, model: String, extra: [String: JSONValue] = [:]) {
        self.provider = provider; self.model = model; self.extra = extra
    }

    var json: JSONValue {
        var object = extra
        object["provider"] = .string(provider); object["model"] = .string(model)
        return .object(object)
    }

    /// Mirrors the desktop editor: objects keep their keys, legacy "provider/model" strings are split.
    static func parse(_ value: JSONValue) -> [FallbackRoute] {
        value.array.compactMap { item in
            switch item {
            case .object(var object):
                let provider = object.removeValue(forKey: "provider")?.string ?? ""
                let model = object.removeValue(forKey: "model")?.string ?? ""
                return FallbackRoute(provider: provider, model: model, extra: object)
            case .string(let text):
                guard let slash = text.firstIndex(of: "/"), slash != text.startIndex else { return FallbackRoute(provider: "", model: text) }
                return FallbackRoute(provider: String(text[..<slash]), model: String(text[text.index(after: slash)...]))
            default: return nil
            }
        }
    }

    static func encode(_ routes: [FallbackRoute]) -> JSONValue {
        .array(routes.filter { !$0.provider.isEmpty && !$0.model.isEmpty }.map(\.json))
    }
}

enum StringListEditing {
    /// Adds a trimmed, non-empty, not-yet-present entry.
    static func adding(_ entry: String, to list: [String]) -> [String] {
        let value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !list.contains(value) else { return list }
        return list + [value]
    }
    static func removing(at offsets: IndexSet, from list: [String]) -> [String] {
        list.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
    }
    static func moving(from source: IndexSet, to destination: Int, in list: [String]) -> [String] {
        let moving = source.sorted().map { list[$0] }
        var rest = list.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let insertion = destination - source.filter { $0 < destination }.count
        rest.insert(contentsOf: moving, at: max(0, min(insertion, rest.count)))
        return rest
    }
    static func strings(_ value: JSONValue) -> [String] {
        value.array.map { if case .string(let text) = $0 { text } else { $0.displayText } }
    }
}

enum SettingsCatalog {
    // MARK: Pages

    static let sections: [SettingsSection] = [
        SettingsSection(id: "model", title: "Model", symbol: "cpu", summary: "Main, fallback and helper models", pages: [
            SettingsPage(id: "model.main", title: "Main model", symbol: "shippingbox", summary: "Provider, reasoning, speed",
                         fields: ["model", "model_context_length", "agent.reasoning_effort", "agent.service_tier", "agent.fast_auto_seconds"], prefixes: ["model."]),
            SettingsPage(id: "model.fallbacks", title: "Fallback models", symbol: "arrow.triangle.branch", summary: "If the main model fails",
                         fields: ["fallback_providers"], prefixes: ["fallback."]),
            SettingsPage(id: "model.auxiliary", title: "Helper models", symbol: "cpu", summary: "Vision, titles, voice…",
                         fields: [], prefixes: ["auxiliary."]),
            SettingsPage(id: "model.moa", title: "Mixture of Agents", symbol: "person.3", summary: "Several models, one answer",
                         fields: [], prefixes: ["moa."])
        ]),
        SettingsSection(id: "chat", title: "Conversation", symbol: "bubble.left.and.bubble.right", summary: "Personality, time zone, images", pages: [
            SettingsPage(id: "chat.behavior", title: "Behavior", symbol: "bubble.left", summary: "Personality, time zone, reasoning",
                         fields: ["display.personality", "timezone", "display.show_reasoning"], prefixes: []),
            SettingsPage(id: "chat.attachments", title: "Attachments", symbol: "photo", summary: "Images sent to the model",
                         fields: ["agent.image_input_mode"], prefixes: ["attachments."])
        ]),
        SettingsSection(id: "workspace", title: "Workspace", symbol: "folder", summary: "Projects, shell, files", pages: [
            SettingsPage(id: "workspace.projects", title: "Projects and discovery", symbol: "folder", summary: "Workspace and repositories",
                         fields: ["terminal.cwd"], prefixes: ["desktop.repo_scan_"]),
            SettingsPage(id: "workspace.shell", title: "Shell environment", symbol: "terminal", summary: "Persistent shell, variables",
                         fields: ["terminal.persistent_shell", "terminal.env_passthrough"], prefixes: []),
            SettingsPage(id: "workspace.files", title: "Files and execution", symbol: "doc.text", summary: "File reading, code execution",
                         fields: ["code_execution.mode", "file_read_max_chars", "context_file_max_chars", "context_file_read_timeout"], prefixes: ["code_execution."])
        ]),
        SettingsSection(id: "safety", title: "Security", symbol: "lock.shield", summary: "Approvals and privacy", pages: [
            SettingsPage(id: "safety.approvals", title: "Approvals", symbol: "hand.raised", summary: "When Hermes must ask you",
                         fields: ["command_allowlist"], prefixes: ["approvals."]),
            SettingsPage(id: "safety.privacy", title: "Privacy and network", symbol: "lock", summary: "Secrets, private addresses, proxy",
                         fields: [], prefixes: ["security.", "privacy.", "proxy.", "auth."]),
            SettingsPage(id: "safety.checkpoints", title: "Restore points", symbol: "archivebox", summary: "A copy before files change",
                         fields: [], prefixes: ["checkpoints."])
        ]),
        SettingsSection(id: "browser", title: "Browser", symbol: "globe", summary: "Sign-ins, private addresses", pages: [
            SettingsPage(id: "browser.profile", title: "Browser profile", symbol: "person.crop.circle", summary: "Use your own sign-ins",
                         fields: ["browser.use_real_profile"], prefixes: ["browser.real_profile_"]),
            SettingsPage(id: "browser.network", title: "Local and private URLs", symbol: "network", summary: "Access to the local network",
                         fields: ["browser.allow_private_urls", "browser.auto_local_for_private_urls"], prefixes: []),
            SettingsPage(id: "browser.engine", title: "Engine and time limits", symbol: "gearshape", summary: "Backend, timeouts, extensions",
                         fields: [], prefixes: ["browser."])
        ]),
        SettingsSection(id: "memory", title: "Memory", symbol: "brain", summary: "Persistent memory, context", pages: [
            SettingsPage(id: "memory.persistent", title: "Persistent memory", symbol: "brain", summary: "What it keeps between chats",
                         fields: [], prefixes: ["memory."]),
            SettingsPage(id: "memory.context", title: "Context and compression", symbol: "doc.text.magnifyingglass", summary: "Long chats",
                         fields: [], prefixes: ["context.", "compression.", "auxiliary.compression."])
        ]),
        SettingsSection(id: "voice", title: "Voice", symbol: "waveform", summary: "Voice chat, transcription, spoken replies", pages: [
            SettingsPage(id: "voice.conversation", title: "Voice chat", symbol: "mic", summary: "Mode, listen, interrupt",
                         fields: ["voice.voice_chat_mode", "voice.max_recording_seconds", "voice.client_direct"], prefixes: ["voice.gpt_live.", "voice."]),
            SettingsPage(id: "voice.transcription", title: "Voice recognition", symbol: "text.bubble", summary: "How your voice becomes text",
                         fields: [], prefixes: ["stt."]),
            SettingsPage(id: "voice.speech", title: "Spoken voice", symbol: "speaker.wave.2", summary: "How your agent sounds",
                         fields: ["voice.auto_tts"], prefixes: ["tts."])
        ]),
        SettingsSection(id: "advanced", title: "Advanced", symbol: "wrench.and.screwdriver", summary: "Execution, tools, terminal", pages: [
            SettingsPage(id: "advanced.runtime", title: "Agent limits", symbol: "cpu", summary: "Steps, retries, timeouts",
                         fields: ["agent.max_turns", "agent.api_max_retries"], prefixes: ["agent."]),
            SettingsPage(id: "advanced.tools", title: "Access to tools", symbol: "wrench", summary: "Enabled toolsets",
                         fields: ["toolsets", "agent.tool_use_enforcement", "agent.disabled_toolsets"], prefixes: ["tools."]),
            SettingsPage(id: "advanced.terminal", title: "Terminal backend", symbol: "terminal", summary: "Local, Docker, SSH…",
                         fields: [], prefixes: ["terminal."]),
            SettingsPage(id: "advanced.delegation", title: "Sub-agents", symbol: "person.2", summary: "Delegation and parallel work",
                         fields: [], prefixes: ["delegation."]),
            SettingsPage(id: "advanced.output", title: "Output limits", symbol: "text.alignleft", summary: "Tool output size",
                         fields: [], prefixes: ["tool_output."]),
            SettingsPage(id: "advanced.updates", title: "Updates", symbol: "arrow.down.circle", summary: "Updates to Hermes",
                         fields: [], prefixes: ["updates."])
        ])
    ]

    static let pages: [SettingsPage] = sections.flatMap(\.pages)

    static func page(id: String) -> SettingsPage? { pages.first { $0.id == id } }
    static func section(of pageID: String) -> SettingsSection? { sections.first { $0.pages.contains { $0.id == pageID } } }

    /// Explicit fields win (in section order), then the longest matching prefix.
    static func pageID(for key: String) -> String? {
        if let page = pages.first(where: { $0.fields.contains(key) }) { return page.id }
        var best: (page: String, length: Int)?
        for page in pages {
            for prefix in page.prefixes where key.hasPrefix(prefix) && prefix.count > (best?.length ?? 0) {
                best = (page.id, prefix.count)
            }
        }
        return best?.page
    }

    /// Keys of one page: declared fields first, then the rest alphabetically.
    static func keys(on pageID: String, from all: [String]) -> [String] {
        guard let page = page(id: pageID) else { return [] }
        let mine = Set(all.filter { self.pageID(for: $0) == pageID })
        let declared = page.fields.filter { mine.contains($0) }
        return declared + mine.subtracting(declared).sorted()
    }

    /// Every key no page claims, grouped by its first path component ("Autres réglages").
    static func otherGroups(_ all: [String]) -> [(id: String, title: String, keys: [String])] {
        let unclaimed = all.filter { pageID(for: $0) == nil }
        let grouped = Dictionary(grouping: unclaimed) { $0.contains(".") ? String($0.split(separator: ".")[0]) : "general" }
        return grouped.map { (id: $0.key, title: groupTitle($0.key), keys: $0.value.sorted()) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    static func groupTitle(_ id: String) -> String {
        groupTitles[id] ?? id.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private static let groupTitles: [String: String] = [
        "general": "General", "display": "Display", "discord": "Discord", "gateway": "Gateway", "dashboard": "Web dashboard",
        "cron": "Routines", "kanban": "Kanban", "secrets": "Secrets", "desktop": "Desktop app",
        "wake_word": "Wake word", "skills": "Skills", "sessions": "Sessions", "monitoring": "Monitoring",
        "tool_loop_guardrails": "Tool safeguards", "lsp": "Language Servers (LSP)", "web": "Web search",
        "curator": "Curator", "computer_use": "Computer control", "bedrock": "AWS Bedrock", "slack": "Slack",
        "plugins": "Extensions", "vault": "Vault", "telegram": "Telegram", "streaming": "Streaming",
        "local_runtime": "Local execution", "bot_desktop": "Desktop bot", "x_search": "Search X",
        "model_catalog": "Model catalog", "mattermost": "Mattermost", "loops": "Loops", "openrouter": "OpenRouter",
        "nous": "Nous Portal", "matrix": "Matrix", "logging": "Logs", "human_delay": "Simulated typing delay",
        "database": "Database", "vision": "Vision", "vertex": "Vertex AI", "onboarding": "Onboarding",
        "mcp": "MCP", "bot_mode": "Bot mode", "whatsapp": "WhatsApp", "telemetry": "Telemetry", "honcho": "Honcho",
        "goals": "Goals", "network": "Network", "session": "Session", "runtime": "Execution", "doctor": "Diagnostics",
        "models_dev": "models.dev", "prompt_caching": "Prompt caching", "connections": "Connections", "providers": "Providers"
    ]

    // MARK: Field kinds

    static let secretComponents: Set<String> = ["api_key", "password", "password_hash", "secret", "session_key", "access_key", "secret_key"]

    static func isSecret(_ key: String) -> Bool {
        let last = key.split(separator: ".").last.map(String.init) ?? key
        return secretComponents.contains(last) || last.hasSuffix("_api_key") || last.hasSuffix("_password")
    }

    /// Changes that alter what the agent may do on its own ask for a confirmation first.
    static func isSensitive(_ key: String) -> Bool {
        ["approvals.", "security.", "privacy.", "proxy.", "auth."].contains { key.hasPrefix($0) }
            || ["command_allowlist", "terminal.backend", "toolsets", "code_execution.mode", "browser.use_real_profile",
                "browser.allow_private_urls", "browser.allow_unsafe_evaluate", "delegation.subagent_auto_approve", "hooks_auto_accept"].contains(key)
    }

    static func kind(key: String, schema: JSONValue, value: JSONValue, defaultValue: JSONValue) -> ConfigFieldKind {
        if isSecret(key) { return .secret }
        let type = schema["type"].string
        if type == "boolean" { return .toggle }
        let options = schema["options"].array.map(\.displayText)
        let known = enumOptions[key] ?? (key.hasSuffix(".reasoning_effort") ? [""] + reasoningEfforts : nil)
        if !options.isEmpty || known != nil {
            return .choice(options: options.isEmpty ? known ?? [] : options,
                           freeInput: freeInputKeys.contains(key), searchable: schema["searchable"].bool || options.count > 40)
        }
        switch type {
        case "number": return .number
        case "list":
            if objectListKeys.contains(key) { return .structured(isArray: true) }
            let sample = value.isNull ? defaultValue : value
            return sample.array.allSatisfy { if case .string = $0 { true } else { false } } ? .stringList : .structured(isArray: true)
        case "object": return .structured(isArray: false)
        default:
            if defaultValue.isNull {
                switch value {
                case .bool: return .toggle
                case .number: return .number
                case .array: return .structured(isArray: true)
                case .object: return .structured(isArray: false)
                case .null: return .loose
                case .string: break
                }
            }
            let text = value.string
            return .text(long: type == "text" || longTextKeys.contains(key) || text.count > 80 || text.contains("\n"))
        }
    }

    /// Parses a typed value for a field that has no declared type.
    static func looseValue(_ text: String) -> JSONValue {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .null }
        if let number = number(trimmed) { return .number(number) }
        switch trimmed.lowercased() {
        case "true", "yes", "oui": return .bool(true)
        case "false", "no", "non": return .bool(false)
        default: return .string(text)
        }
    }

    /// Accepts "1,5" as well as "1.5"; rejects non-finite input.
    static func number(_ text: String) -> Double? {
        let normalized = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "\u{202F}", with: "").replacingOccurrences(of: " ", with: "")
        guard !normalized.isEmpty, let value = Double(normalized), value.isFinite else { return nil }
        return value
    }

    /// Whether a value differs from the server default (missing defaults never count as modified).
    static func isModified(value: JSONValue, defaultValue: JSONValue?) -> Bool {
        guard let defaultValue else { return false }
        if value.isNull && defaultValue.isNull { return false }
        if case .number(let left) = value, case .number(let right) = defaultValue { return abs(left - right) > 1e-9 }
        return value != defaultValue
    }

    // MARK: Voice providers

    static let sttProviders = ["local", "groq", "openai", "mistral", "xai", "elevenlabs", "deepinfra"]
    static let ttsProviders = ["edge", "elevenlabs", "openai", "neutts", "minimax", "mistral", "gemini", "gemini-voix", "xai", "kittentts", "piper"]
    /// Providers whose live transcription session shows text while you speak.
    static let liveTranscriptionProviders: Set<String> = ["openai", "xai", "elevenlabs"]
    /// Providers that stream chunked PCM audio (lowest latency) rather than one clip per sentence.
    static let streamingSpeechProviders: Set<String> = ["openai", "elevenlabs", "gemini", "gemini-voix"]
    /// Plugin providers that read another provider's settings section (`gemini-voix` → `tts.gemini.*`).
    static func settingsSection(_ provider: String) -> String { provider == "gemini-voix" ? "gemini" : provider }
    /// Engines that run on the Hermes server itself, without a provider key.
    static let keylessVoiceProviders: Set<String> = ["local", "edge", "neutts", "kittentts", "piper"]

    /// Environment variables Hermes reads for each voice provider (any one is enough).
    static func voiceKeyNames(_ provider: String) -> [String] {
        switch provider {
        case "openai": ["VOICE_TOOLS_OPENAI_KEY", "OPENAI_API_KEY"]
        case "elevenlabs": ["ELEVENLABS_API_KEY"]
        case "groq": ["GROQ_API_KEY"]
        case "mistral": ["MISTRAL_API_KEY"]
        case "xai": ["XAI_API_KEY"]
        case "deepinfra": ["DEEPINFRA_API_KEY"]
        case "minimax": ["MINIMAX_API_KEY", "MINIMAX_CN_API_KEY"]
        case "gemini", "gemini-voix": ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
        default: []
        }
    }

    /// The desktop only renders fields of the selected TTS/STT provider (`voiceFieldVisible`).
    static func voiceFieldVisible(_ key: String, config: JSONValue) -> Bool {
        let parts = key.split(separator: ".").map(String.init)
        guard parts.count >= 3, ["tts", "stt"].contains(parts[0]), parts[1] != "streaming" else { return true }
        let domain = parts[0]
        guard sttProviders.contains(parts[1]) || ttsProviders.contains(parts[1]) || parts[1] == "deepinfra" else { return true }
        if domain == "stt", config.at("stt.enabled") == .bool(false) { return false }
        let selected = config.at("\(domain).provider").string
        return parts[1] == settingsSection(selected.isEmpty ? (domain == "tts" ? "edge" : "local") : selected)
    }

    static let openAITTS1Voices: Set<String> = ["alloy", "ash", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer"]

    /// Options for a field, narrowed by context and always including the current value.
    static func options(for key: String, base: [String], current: String, config: JSONValue) -> [String] {
        var options = base
        if key == "tts.openai.voice", ["tts-1", "tts-1-hd"].contains(config.at("tts.openai.model").string) {
            options = options.filter { openAITTS1Voices.contains($0) }
        }
        if !current.isEmpty && !options.contains(current) { options.append(current) }
        return options
    }

    // MARK: Search

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
    }

    /// Every word of the query must appear in the key, its label or its description.
    static func matches(_ query: String, key: String, description: String?) -> Bool {
        let haystack = normalized("\(key) \(key.replacingOccurrences(of: "_", with: " ")) \(label(key)) \(description ?? "")")
        return normalized(query).split(whereSeparator: \.isWhitespace).allSatisfy { haystack.contains($0) }
    }

    /// Path shown under a search result, e.g. "Voix › Synthèse vocale".
    static func location(of key: String) -> String {
        if let id = pageID(for: key), let page = page(id: id), let section = section(of: id) { return "\(section.title) › \(page.title)" }
        let group = key.contains(".") ? String(key.split(separator: ".")[0]) : "general"
        return "Other settings › \(groupTitle(group))"
    }

    // MARK: Copy

    static func label(_ key: String) -> String {
        if let label = labels[key] { return label }
        let last = key.split(separator: ".").last.map(String.init) ?? key
        if let label = componentLabels[last] { return label }
        let words = last.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// English copy first, then the server description unless it only restates the key.
    static func description(_ key: String, schema: JSONValue) -> String? {
        if let text = descriptions[key] { return text }
        let server = schema["description"].string.trimmingCharacters(in: .whitespacesAndNewlines)
        let squash: (String) -> String = { normalized($0).filter { $0.isLetter || $0.isNumber } }
        guard !server.isEmpty, squash(server) != squash(key), squash(server) != squash(label(key)) else { return nil }
        return server
    }

    static func optionLabel(_ option: String, key: String) -> String {
        if let label = optionLabels[key]?[option] { return label }
        if key.hasSuffix("reasoning_effort"), let label = reasoningLabels[option] { return label }
        if option.isEmpty {
            switch key {
            case "display.personality": return "None"
            case "memory.provider": return "Built-in memory only"
            case "timezone": return "System time zone"
            default: return "None"
            }
        }
        return option
    }

    static let reasoningEfforts = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
    static let reasoningLabels: [String: String] = [
        "": "Inherit", "none": "Off", "minimal": "Minimal", "low": "Low", "medium": "Medium",
        "high": "High", "xhigh": "Very high", "max": "Max", "ultra": "Ultra"
    ]

    static let providerNames: [String: String] = [
        "local": "Local (faster-whisper)", "groq": "Groq", "openai": "OpenAI", "mistral": "Mistral", "xai": "xAI (Grok)",
        "elevenlabs": "ElevenLabs", "deepinfra": "DeepInfra", "edge": "Edge (Microsoft)", "neutts": "NeuTTS",
        "minimax": "MiniMax", "gemini": "Gemini", "gemini-voix": "Gemini 3.8 · Custom voice", "kittentts": "KittenTTS", "piper": "Piper"
    ]

    static let optionLabels: [String: [String: String]] = [
        "agent.reasoning_effort": ["": "Default (medium)"],
        "delegation.reasoning_effort": ["": "Inherit from agent"],
        "approvals.mode": ["smart": "Hermes decides when to ask", "manual": "Ask me", "off": "Never ask for approval"],
        "approvals.cron_mode": ["deny": "Deny", "approve": "Allow"],
        "approvals.single_query_mode": ["deny": "Deny", "approve": "Allow"],
        "approvals.unattended_mode": ["deny": "Deny", "approve": "Allow"],
        "voice.voice_chat_mode": ["chained": "Chained", "gpt-live": "GPT-Live"],
        "agent.image_input_mode": ["auto": "Automatic", "native": "Image sent to the model", "text": "Text description"],
        "code_execution.mode": ["project": "This project only", "strict": "Strict"],
        "context.engine": ["compressor": "Compression", "default": "Default", "custom": "Custom"],
        "agent.service_tier": ["": "Default", "normal": "Standard", "fast": "Fast", "ultrafast": "Ultrafast",
                               "auto": "Fast start for each turn", "cold": "Fast first turn"],
        "terminal.backend": ["local": "Local", "docker": "Docker", "ssh": "SSH", "modal": "Modal", "daytona": "Daytona",
                             "vercel_sandbox": "Vercel Sandbox", "singularity": "Singularity"],
        "stt.provider": providerNames, "tts.provider": providerNames,
        "updates.non_interactive_local_changes": ["stash": "Keep (stash)", "discard": "Discard"],
        "voice.submit_mode": ["direct": "Send right away", "draft": "Let me edit first"],
        "browser.dialog_policy": ["must_respond": "Reply", "auto_dismiss": "Close", "auto_accept": "Accept"],
        "display.busy_input_mode": ["interrupt": "Interrupt", "queue": "File", "steer": "Redirect"],
        "tts.neutts.device": ["cpu": "Processor (CPU)", "cuda": "NVIDIA GPU (CUDA)", "mps": "Apple GPU (MPS)"]
    ]

    /// Select options the server schema declares as plain strings (desktop `ENUM_OPTIONS`).
    static let enumOptions: [String: [String]] = [
        "agent.image_input_mode": ["auto", "native", "text"],
        "agent.reasoning_effort": reasoningEfforts,
        "approvals.cron_mode": ["deny", "approve"], "approvals.single_query_mode": ["deny", "approve"], "approvals.unattended_mode": ["deny", "approve"],
        "code_execution.mode": ["project", "strict"],
        "context.engine": ["compressor", "default", "custom"],
        "voice.voice_chat_mode": ["chained", "gpt-live"],
        "voice.submit_mode": ["direct", "draft"],
        "browser.dialog_policy": ["must_respond", "auto_dismiss", "auto_accept"],
        "voice.gpt_live.voice": ["marin", "cedar", "quartz", "ripple", "vesper", "willow", "stone", "gleam", "meridian", "bossa", "tempo", "beacon", "delta", "cinder"],
        "tts.openai.voice": ["alloy", "ash", "ballad", "cedar", "coral", "echo", "fable", "marin", "nova", "onyx", "sage", "shimmer", "verse"],
        "tts.openai.model": ["gpt-4o-mini-tts", "tts-1", "tts-1-hd"],
        "tts.edge.voice": ["en-US-AvaMultilingualNeural", "en-US-AndrewMultilingualNeural", "en-US-EmmaMultilingualNeural", "en-US-BrianMultilingualNeural", "en-US-AriaNeural", "en-US-JennyNeural", "en-GB-SoniaNeural"],
        "tts.elevenlabs.model_id": ["eleven_v3", "eleven_ttv_v3", "eleven_multilingual_v2", "eleven_turbo_v2", "eleven_turbo_v2_5", "eleven_flash_v2", "eleven_flash_v2_5"],
        "tts.gemini.model": ["gemini-2.5-flash-preview-tts", "gemini-2.5-pro-preview-tts"],
        "tts.gemini.voice": ["Zephyr", "Puck", "Charon", "Kore", "Fenrir", "Leda", "Orus", "Aoede", "Callirrhoe", "Autonoe", "Enceladus", "Iapetus",
                             "Umbriel", "Algieba", "Despina", "Erinome", "Algenib", "Rasalgethi", "Laomedeia", "Achernar", "Alnilam", "Schedar",
                             "Gacrux", "Pulcherrima", "Achird", "Zubenelgenubi", "Vindemiatrix", "Sadachbia", "Sadaltager", "Sulafat"],
        "tts.xai.voice_id": ["eve"],
        "tts.minimax.model": ["speech-02-hd", "speech-02-turbo"],
        "tts.mistral.model": ["voxtral-mini-tts-2603"],
        "tts.kittentts.model": ["KittenML/kitten-tts-nano-0.8-int8", "KittenML/kitten-tts-micro-0.8-int8", "KittenML/kitten-tts-mini-0.8-int8"],
        "tts.kittentts.voice": ["Jasper"],
        "tts.piper.voice": ["en_US-lessac-medium", "en_US-amy-medium", "en_US-ryan-high", "en_GB-alan-medium"],
        "tts.neutts.model": ["neuphonic/neutts-air-q4-gguf", "neuphonic/neutts-air-q8-gguf", "neuphonic/neutts-air"],
        "tts.neutts.device": ["cpu", "cuda", "mps"],
        "stt.elevenlabs.model_id": ["scribe_v2", "scribe_v1"],
        "stt.local.model": ["tiny", "base", "small", "medium", "large-v3", "turbo"],
        "stt.openai.model": ["whisper-1", "gpt-4o-mini-transcribe", "gpt-4o-transcribe", "gpt-transcribe"],
        "stt.openai.streaming_model": ["gpt-live-transcribe", "gpt-transcribe", "gpt-4o-transcribe", "gpt-4o-mini-transcribe"],
        "stt.groq.model": ["whisper-large-v3-turbo", "whisper-large-v3"],
        "stt.mistral.model": ["voxtral-mini-latest", "voxtral-mini-2602"],
        "stt.xai.model": ["grok-voice-transcribe-2.0", "grok-voice-transcribe-1.0"],
        "updates.non_interactive_local_changes": ["stash", "discard"]
    ]

    /// A ChatGPT sign-in has its own voices and refuses the API's.
    static let chatGPTLiveVoices = ["sol", "arbor", "breeze", "cove", "ember", "juniper", "maple", "spruce", "vale"]

    /// Open-world names: the options are suggestions, any value is accepted.
    static let freeInputKeys: Set<String> = [
        "tts.edge.voice", "voice.gpt_live.voice", "tts.openai.model", "tts.openai.voice", "tts.elevenlabs.voice_id", "tts.elevenlabs.model_id",
        "stt.openai.model", "stt.groq.model", "stt.mistral.model", "stt.xai.model", "stt.deepinfra.model", "tts.gemini.model", "tts.gemini.voice",
        "tts.xai.voice_id", "tts.minimax.model", "tts.minimax.voice_id", "tts.mistral.model", "tts.mistral.voice_id", "tts.neutts.model",
        "tts.kittentts.model", "tts.kittentts.voice", "tts.piper.voice", "tts.deepinfra.model", "tts.deepinfra.voice"
    ]

    static let objectListKeys: Set<String> = ["fallback_providers", "delegation.fallback_providers"]

    static let longTextKeys: Set<String> = [
        "approvals.smart_policy", "voice.gpt_live.instructions", "agent.coding_instructions", "agent.environment_hint", "stt.local.initial_prompt"
    ]

    /// Generic names for the last path component (auxiliary task blocks and the like).
    static let componentLabels: [String: String] = [
        "provider": "Provider", "model": "Model", "base_url": "Endpoint URL", "api_key": "API key",
        "timeout": "Time limit (s)", "extra_body": "Extra request settings", "reasoning_effort": "Reasoning",
        "download_timeout": "Download time (s)", "enabled": "Enabled", "api_mode": "API mode", "language": "Language",
        "voice": "Voice", "voice_id": "Voice", "model_id": "Model"
    ]

    static let labels: [String: String] = [
        "model": "Default model", "model_context_length": "Context window override",
        "fallback_providers": "Fallback models", "toolsets": "Enabled toolsets", "timezone": "Time zone",
        "display.personality": "Personality", "display.show_reasoning": "Show reasoning",
        "desktop.repo_scan_enabled": "Discover repositories automatically", "desktop.repo_scan_roots": "Folders to search for repositories",
        "desktop.repo_scan_exclude_paths": "Folders to skip",
        "agent.max_turns": "Maximum agent steps", "agent.image_input_mode": "Image attachments", "agent.api_max_retries": "API retries",
        "agent.service_tier": "Speed (service level)", "agent.tool_use_enforcement": "Tool use enforcement",
        "agent.reasoning_effort": "Reasoning", "agent.fast_auto_seconds": "Automatic fast mode length (s)",
        "agent.disabled_toolsets": "Disabled toolsets",
        "terminal.cwd": "Working folder", "terminal.backend": "Execution backend", "terminal.timeout": "Command timeout",
        "terminal.persistent_shell": "Persistent shell", "terminal.env_passthrough": "Environment variables to pass on",
        "terminal.docker_image": "Docker image", "terminal.singularity_image": "Singularity image", "terminal.modal_image": "Modal image",
        "terminal.daytona_image": "Daytona image",
        "file_read_max_chars": "File reading limit",
        "tool_output.max_bytes": "Terminal output limit", "tool_output.max_lines": "File pagination limit",
        "tool_output.max_line_length": "Line length limit", "code_execution.mode": "Code execution mode",
        "approvals.mode": "When to ask me", "approvals.timeout": "Time to answer (s)", "approvals.cron_mode": "Risky actions in routines",
        "approvals.single_query_mode": "Risky actions outside a chat", "approvals.unattended_mode": "Risky automated actions",
        "approvals.deny": "Always blocked commands", "command_allowlist": "Always allowed commands",
        "approvals.smart_policy": "How Hermes should decide", "approvals.denial_breaker_threshold": "Refusals in a row before stopping",
        "approvals.destructive_slash_confirm": "Confirm destructive commands", "approvals.mcp_reload_confirm": "Confirm MCP reload",
        "security.redact_secrets": "Hide secrets", "security.allow_private_urls": "Allow private web addresses",
        "browser.allow_private_urls": "Private addresses in the browser", "browser.auto_local_for_private_urls": "Local browser for private addresses",
        "browser.use_real_profile": "Use my real browser profile",
        "checkpoints.enabled": "File restore points", "checkpoints.max_snapshots": "Restore points to keep",
        "voice.max_recording_seconds": "Maximum recording time", "voice.auto_tts": "Read replies aloud",
        "voice.voice_chat_mode": "Voice chat mode", "voice.gpt_live.voice": "GPT-Live voice", "voice.gpt_live.instructions": "GPT-Live personality",
        "voice.gpt_live.model": "GPT-Live model", "voice.client_direct": "Direct voice connection",
        "voice.silence_duration": "Silence before sending (s)", "voice.silence_threshold": "Silence threshold",
        "voice.barge_in": "Interrupt by speaking", "voice.barge_in_grace_seconds": "Delay before you can interrupt (s)",
        "voice.barge_in_threshold_multiplier": "Loudness needed to interrupt", "voice.stop_phrases": "Stop phrases",
        "voice.record_key": "Recording shortcut", "voice.submit_mode": "After transcription",
        "voice.beep_enabled": "Start and end beep", "voice.beep_volume": "Beep volume", "voice.thinking_sound": "Thinking sound",
        "stt.enabled": "Voice recognition", "stt.echo_transcripts": "Show transcripts in the chat", "stt.provider": "Voice recognition provider",
        "stt.streaming": "Live transcription", "stt.language": "Default language",
        "stt.cloud_trim_silence": "Trim silence before sending", "stt.cloud_trim_threshold_db": "Silence threshold (dB)",
        "stt.cloud_trim_keep_ms": "Margin kept (ms)",
        "stt.local.model": "Local transcription model", "stt.local.language": "Transcription language",
        "stt.openai.model": "OpenAI STT model", "stt.openai.streaming_model": "OpenAI live transcription model",
        "stt.openai.language": "OpenAI language", "stt.groq.model": "Groq STT model", "stt.mistral.model": "Mistral STT model",
        "stt.xai.model": "xAI STT model", "stt.deepinfra.model": "DeepInfra STT model",
        "stt.elevenlabs.model_id": "ElevenLabs STT model", "stt.elevenlabs.language_code": "ElevenLabs language",
        "stt.elevenlabs.tag_audio_events": "Tag audio events", "stt.elevenlabs.diarize": "Speaker identification",
        "tts.provider": "Spoken voice provider", "tts.edge.voice": "Edge voice", "tts.openai.model": "OpenAI TTS model",
        "tts.openai.voice": "OpenAI voice", "tts.elevenlabs.voice_id": "ElevenLabs voice", "tts.elevenlabs.model_id": "ElevenLabs model",
        "tts.xai.voice_id": "xAI (Grok) voice", "tts.xai.language": "xAI language", "tts.xai.speed": "xAI speed",
        "tts.xai.auto_speech_tags": "Automatic xAI voice tags", "tts.xai.optimize_streaming_latency": "xAI latency",
        "tts.xai.sample_rate": "xAI sample rate", "tts.xai.bit_rate": "xAI bit rate",
        "tts.minimax.model": "MiniMax TTS model", "tts.minimax.voice_id": "MiniMax voice", "tts.mistral.model": "Mistral TTS model",
        "tts.mistral.voice_id": "Mistral voice", "tts.gemini.model": "Gemini TTS model", "tts.gemini.voice": "Gemini voice",
        "tts.neutts.model": "NeuTTS model", "tts.neutts.device": "NeuTTS device", "tts.kittentts.model": "KittenTTS model",
        "tts.kittentts.voice": "KittenTTS voice", "tts.piper.voice": "Piper voice", "tts.deepinfra.model": "DeepInfra TTS model",
        "tts.deepinfra.voice": "DeepInfra voice", "tts.keep_warm_seconds": "Keep engine ready (s)",
        "tts.streaming.min_len": "Minimum segment length",
        "memory.memory_enabled": "Persistent memory", "memory.user_profile_enabled": "User profile", "memory.memory_char_limit": "Memory budget",
        "memory.user_char_limit": "Profile budget", "memory.provider": "Memory provider", "memory.write_approval": "Approve new memories",
        "memory.nudge_interval": "Memory reminder (turns)",
        "context.engine": "Context engine", "compression.enabled": "Automatic compression", "compression.threshold": "Compression threshold",
        "compression.codex_gpt55_autoraise": "Raise the Codex threshold automatically", "compression.target_ratio": "Compression target",
        "compression.protect_last_n": "Recent messages to keep whole", "auxiliary.compression.timeout": "Compression time limit (s)",
        "delegation.model": "Sub-agent model", "delegation.provider": "Sub-agent provider", "delegation.max_iterations": "Sub-agent step limit",
        "delegation.max_concurrent_children": "Parallel sub-agents", "delegation.child_timeout_seconds": "Sub-agent time limit (s)",
        "delegation.reasoning_effort": "Sub-agent reasoning",
        "updates.non_interactive_local_changes": "Local changes when updating"
    ]

    static let descriptions: [String: String] = [
        "model_context_length": "In tokens, for the main model only. 0 uses the detected size.",
        "fallback_providers": "If the default model fails, Hermes tries these providers and models in order.",
        "display.personality": "How the agent talks in new chats.",
        "display.show_reasoning": "Show the reasoning sections when the model provides them.",
        "desktop.repo_scan_enabled": "Find Git repositories on the server and show them in Projects.",
        "desktop.repo_scan_roots": "Leave empty to search the home folder.",
        "desktop.repo_scan_exclude_paths": "These folders, and everything in them, are ignored.",
        "timezone": "For example America/New_York. Empty uses the server’s time zone.",
        "browser.use_real_profile": "Hermes copies your default browser’s profile, so it’s signed in where you are. Works with Chromium browsers only.",
        "agent.image_input_mode": "How attached images reach the model.",
        "agent.max_turns": "How many steps the agent can take before Hermes stops it.",
        "agent.service_tier": "Fast mode always, at the start of each reply, or for the first reply only. Needs a model that offers it.",
        "agent.reasoning_effort": "How much the main model thinks in new chats.",
        "terminal.cwd": "Where tools and the terminal start.",
        "terminal.persistent_shell": "Keep the shell open between commands, if the backend allows it.",
        "terminal.env_passthrough": "Variables that tools can read.",
        "terminal.docker_image": "Used when commands run in Docker.",
        "terminal.singularity_image": "Used when commands run in Singularity.",
        "terminal.modal_image": "Used when commands run in Modal.",
        "terminal.daytona_image": "Used when commands run in Daytona.",
        "code_execution.mode": "How tightly code is kept inside the current project.",
        "file_read_max_chars": "Characters Hermes can read from a file at once.",
        "approvals.timeout": "In seconds. Without an answer by then, Hermes refuses the action.",
        "approvals.cron_mode": "Nobody is there to answer. Choose whether to refuse or allow.",
        "approvals.single_query_mode": "Nobody is there to answer. Choose whether to refuse or allow.",
        "approvals.unattended_mode": "Nobody is there to answer. Choose whether to refuse or allow.",
        "approvals.deny": "Refused every time, even when Hermes never asks.",
        "command_allowlist": "Allowed without asking. Always blocked commands still win.",
        "security.redact_secrets": "Hide the secrets Hermes detects from the model, when possible.",
        "checkpoints.enabled": "Save a copy before files change.",
        "memory.memory_enabled": "Remember things that help in later chats.",
        "memory.user_profile_enabled": "Keep a short profile of your preferences.",
        "context.engine": "What to do when a long chat nears the context limit.",
        "compression.enabled": "Summarize older messages when a chat gets long.",
        "compression.codex_gpt55_autoraise": "Wait until 85% for supported ChatGPT Codex models.",
        "auxiliary.compression.timeout": "120 by default. Raise it for slow local models.",
        "voice.auto_tts": "Read every reply aloud.",
        "voice.voice_chat_mode": "Chained mode uses your selected speech recognition and text-to-speech providers. GPT-Live streams audio through OpenAI and sends requests to Hermes. It requires an OpenAI key and costs $0.05 per minute for voice.",
        "voice.gpt_live.voice": "Custom voice IDs work too.",
        "voice.gpt_live.instructions": "Extra instructions for tone, pace and language.",
        "voice.max_recording_seconds": "Beyond this time, the recording stops and your message is sent.",
        "voice.client_direct": "Your iPhone talks to the voice provider directly instead of through the server.",
        "voice.silence_duration": "How long you must be silent before Hermes takes its turn.",
        "voice.silence_threshold": "Anything quieter counts as silence.",
        "voice.barge_in": "Start talking to interrupt the agent.",
        "voice.barge_in_grace_seconds": "The agent can’t be interrupted for this long after it starts talking.",
        "voice.barge_in_threshold_multiplier": "Higher means you must speak louder to interrupt.",
        "voice.stop_phrases": "Say one of these to end the voice chat.",
        "stt.enabled": "Turn your voice into text.",
        "stt.echo_transcripts": "Post the text of each voice message in the chat.",
        "stt.streaming": "Show the text while you speak. Works with OpenAI, xAI and ElevenLabs. If it fails, Hermes transcribes the whole recording.",
        "stt.elevenlabs.language_code": "Optional ISO 639-3 language code. Leave blank for automatic detection by ElevenLabs.",
        "tts.xai.voice_id": "For example eve, or a custom voice ID.",
        "tts.xai.language": "For example en or pt-BR. Use auto to detect it.",
        "tts.xai.speed": "Playback speed. Use 0.7 for slower speech, 1.0 for normal speed, or 1.5 for faster speech.",
        "tts.xai.auto_speech_tags": "Let the model add tags such as [laughing] and [sighs].",
        "tts.xai.optimize_streaming_latency": "Choose 0 for highest quality or 2 for lowest latency.",
        "tts.xai.sample_rate": "Audio sample rate in Hz. Higher rates improve quality and increase file size.",
        "tts.xai.bit_rate": "In bits per second. MP3 only.",
        "tts.neutts.device": "Where NeuTTS runs.",
        "delegation.reasoning_effort": "Empty uses the agent’s own setting.",
        "updates.non_interactive_local_changes": "What happens to changes on the server when Hermes updates itself."
    ]
}
