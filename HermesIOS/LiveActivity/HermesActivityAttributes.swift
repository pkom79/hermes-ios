import ActivityKit
import Foundation

/// A Live Activity for a voice call (`call`, driven by the app) or a reply in progress (`reply`, updated by
/// the app while it runs and by the server's push afterwards). The content-state keys are a contract with the
/// `hermes-ios-push` plugin (`phase`, `title`, `detail`, `muted`, `startedAt`, `updatedAt`): rename none of them.
/// Never put conversation text here: Live Activity pushes travel through Apple without end-to-end encryption.
struct HermesActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// listening, thinking, speaking, waiting, paused (calls) · working, waiting, done, failed, stopped,
        /// restarted (replies)
        var phase: String
        var title: String
        var detail: String
        var muted: Bool
        /// Seconds since 1970: the elapsed timer keeps counting without further updates.
        var startedAt: Double
        /// When this state was known to be true. Missing from servers with an older plugin.
        var updatedAt: Double?

        var start: Date { Date(timeIntervalSince1970: startedAt) }
        /// What a reply card says once nobody has confirmed it for a while: the last fact, never a guess.
        var lastKnown: String {
            guard let updatedAt else { return "Open to check" }
            return "Last update \(Date(timeIntervalSince1970: updatedAt).formatted(date: .omitted, time: .shortened)). Open to check."
        }
        /// How the work ended, or nil while it runs. Only finished work gets a checkmark.
        var endSymbol: String? {
            switch phase {
            case "done": "checkmark"
            case "failed": "exclamationmark"
            case "stopped": "stop.fill"
            case "restarted": "arrow.clockwise"
            default: nil
            }
        }
        var isFinished: Bool { endSymbol != nil }
    }

    var kind: String
    var profile: String
}

extension HermesActivityAttributes.ContentState {
    static func call(title: String, phase: String, muted: Bool, startedAt: Date) -> Self {
        .init(phase: phase, title: title, detail: detail(forCallPhase: phase, muted: muted), muted: muted, startedAt: startedAt.timeIntervalSince1970)
    }

    static func detail(forCallPhase phase: String, muted: Bool) -> String {
        if muted { return "Muted" }
        switch phase {
        case "listening": return "Listening"
        case "thinking": return "Thinking…"
        case "speaking": return "Speaking"
        case "waiting": return "Waiting for your reply"
        case "paused": return "Paused"
        default: return "Voice call"
        }
    }
}
