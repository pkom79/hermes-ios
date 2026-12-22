import AVFoundation
import Foundation

/// Short acknowledgments in the agent's own voice, fetched as a call starts so they play without delay.
/// Without them the call is briefly silent; it never borrows another voice.
@MainActor
enum VoiceFiller {
    struct Clip { let pcm: Data; let sampleRate: Double }

    nonisolated static let phrases = ["Let me check.", "One moment.", "I’ll check that."]
    private static var clips: [String: [Clip]] = [:]
    private static var preparing: Set<String> = []
    private static var position = 0

    /// `voice` names the server, agent and voice the clips belong to. `speak` returns the server's audio data URL.
    static func prepare(_ voice: String, speak: @MainActor (String) async throws -> String) async {
        guard clips[voice] == nil, preparing.insert(voice).inserted else { return }
        defer { preparing.remove(voice) }
        var ready: [Clip] = []
        for phrase in phrases {
            guard let audio = try? await speak(phrase), let clip = await decode(audio) else { return }
            ready.append(clip)
        }
        clips[voice] = ready
    }

    static func next(_ voice: String) -> Clip? {
        guard let ready = clips[voice], !ready.isEmpty else { return nil }
        defer { position += 1 }
        return ready[position % ready.count]
    }

    /// The server's file as 16-bit mono PCM, the format the call's audio engine plays.
    @concurrent private static func decode(_ dataURL: String) async -> Clip? {
        guard let comma = dataURL.firstIndex(of: ","),
              let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])), !data.isEmpty else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-filler-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        guard (try? data.write(to: url, options: .atomic)) != nil,
              let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true),
              file.length > 0, Double(file.length) / file.processingFormat.sampleRate <= 10,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, let samples = buffer.int16ChannelData?[0] else { return nil }
        let channels = Int(file.processingFormat.channelCount)
        let mono = (0..<Int(buffer.frameLength)).map { samples[$0 * channels].littleEndian }
        return Clip(pcm: mono.withUnsafeBufferPointer { Data(buffer: $0) }, sampleRate: file.processingFormat.sampleRate)
    }
}
