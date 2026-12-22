import Foundation

struct VoicePreferences {
    let threshold: Double
    let silenceDuration: Double
    let stopPhrases: [String]
    let isGPTLive: Bool
    /// Which voice the server speaks with, to notice when it changes. Never contains a key.
    let spokenVoice: String
    let bargeIn: Bool
    let bargeInGraceSeconds: Double
    let bargeInThresholdMultiplier: Double
    let maxRecordingSeconds: Double
    /// `stt.streaming`: the server may offer `/api/audio/transcribe-stream` for this profile.
    let liveTranscription: Bool

    /// Hermes' 3 s default suits push-to-talk; a hands-free phone loop ends the turn after
    /// 0.55 s (speech resumed while transcribing is merged, so a pause loses nothing).
    /// Any value the user configured explicitly wins, like the desktop's silence window.
    var endpointSilence: Double { silenceDuration == 3 ? 0.55 : silenceDuration }

    init(_ voice: JSONValue, stt: JSONValue = .null, tts: JSONValue = .null) {
        spokenVoice = Self.spokenVoice(tts)
        threshold = Self.number(voice["silence_threshold"], default: 200, range: 1...32767)
        silenceDuration = Self.number(voice["silence_duration"], default: 3, range: 0.3...30)
        maxRecordingSeconds = Self.number(voice["max_recording_seconds"], default: 120, range: 5...300)
        switch stt["streaming"] {
        case .bool(let value): liveTranscription = value
        case .number(let value): liveTranscription = value != 0
        case .string(let value): liveTranscription = ["1", "true", "yes", "on"].contains(value.trimmingCharacters(in: .whitespaces).lowercased())
        default: liveTranscription = false
        }
        switch voice["stop_phrases"] {
        case .string(let value): stopPhrases = Self.phrases([.string(value)])
        case .array(let values): stopPhrases = Self.phrases(values)
        default: stopPhrases = ["stop"]
        }
        if case .bool(let enabled) = voice["barge_in"] { bargeIn = enabled }
        else { bargeIn = true }
        bargeInGraceSeconds = Self.number(voice["barge_in_grace_seconds"], default: 0.5, range: 0...5)
        bargeInThresholdMultiplier = Self.number(voice["barge_in_threshold_multiplier"], default: 3, range: 1...10)
        let mode = voice["voice_chat_mode"].string.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "_", with: "-")
        isGPTLive = ["gpt-live", "gptlive", "live"].contains(mode)
    }

    static func bounded(_ value: Double, default fallback: Double, range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return fallback }
        return min(range.upperBound, max(range.lowerBound, value))
    }

    private static func number(_ value: JSONValue, default fallback: Double, range: ClosedRange<Double>) -> Double {
        guard case .number(let number) = value else { return fallback }
        return bounded(number, default: fallback, range: range)
    }

    private static func spokenVoice(_ tts: JSONValue) -> String {
        let sections = tts.object
        let voices = sections.keys.sorted().compactMap { name -> String? in
            let voice = sections[name]!["voice"].string + sections[name]!["voice_id"].string
            return voice.isEmpty ? nil : name + "=" + voice
        }
        return ([tts["provider"].string.lowercased()] + voices).joined(separator: ",")
    }

    private static func phrases(_ values: [JSONValue]) -> [String] {
        values.compactMap { value in
            guard case .string(let phrase) = value else { return nil }
            let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }
}

/// Voice settings come from the route Settings uses. Since Hermes 1.0.8 the RPC `config.get`
/// leaves out the voice mode, the chosen voice and the listening settings.
@MainActor
struct NativeVoiceAPI {
    let request: @MainActor (_ path: String, _ body: JSONValue, _ rpc: Bool) async throws -> JSONValue

    func preferences() async throws -> VoicePreferences {
        let config: JSONValue
        do { config = try await request("/api/config", .null, false) }
        catch let failure as RPCFailure where [404, 405].contains(failure.code) {
            config = try await request("config.get", ["key": "full"], true)["config"]
        }
        // Keep only non-secret voice preferences; don't retain the full config.
        return VoicePreferences(config["voice"], stt: config["stt"], tts: config["tts"])
    }

    func transcribe(_ recording: Data, mimeType: String) async throws -> String {
        try Task.checkCancellation()
        let dataURL = await Task.detached(priority: .userInitiated) {
            "data:\(mimeType);base64,\(recording.base64EncodedString())"
        }.value
        try Task.checkCancellation()
        let result = try await audioRequest("/api/audio/transcribe", body: [
            "data_url": .string(dataURL), "mime_type": .string(mimeType)
        ], unavailable: "This Hermes server can’t transcribe audio from your iPhone. Update Hermes, or check that its audio service works at this address.")
        return result["transcript"].string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func speech(_ text: String) async throws -> String {
        let result = try await audioRequest("/api/audio/speak", body: ["text": .string(text)],
            unavailable: "This Hermes server can’t play its voice on your iPhone. The reply is in the chat. Update Hermes, or check its audio service.")
        return result["data_url"].string
    }

    private func audioRequest(_ path: String, body: JSONValue, unavailable: String) async throws -> JSONValue {
        do { return try await request(path, body, false) }
        catch let failure as RPCFailure where [404, 405].contains(failure.code) {
            throw RPCFailure(unavailable, code: failure.code)
        }
    }
}
