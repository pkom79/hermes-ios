import Foundation

/// Prepare short acknowledgments locally so an incoming reply can replace them immediately.
@MainActor
enum VoiceFiller {
    nonisolated static let phrases = ["Let me check.", "One moment.", "I’ll check that."]
    private static var clips: [LocalSpeech.Rendered] = []
    private static var preparing = false
    private static var position = 0

    static func prepare() async {
        guard !preparing, clips.isEmpty else { return }
        preparing = true
        defer { preparing = false }
        let speech = LocalSpeech()
        for phrase in phrases {
            if let clip = await speech.render(phrase) { clips.append(clip) }
        }
    }

    static func next() -> LocalSpeech.Rendered? {
        guard !clips.isEmpty else { return nil }
        defer { position = (position + 1) % clips.count }
        return clips[position]
    }
}
