import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// Lock Screen card and Dynamic Island for a voice call or a reply in progress, with buttons that act on it
/// (mute, end the call, stop the reply) through `LiveActivityIntent`s handled by the app.
struct HermesLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: HermesActivityAttributes.self) { context in
            LockScreenActivity(context: context)
                .activityBackgroundTint(ActivityStyle.card)
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: context.attributes.kind == "call" ? "hermesios://voice" : "hermesios://open"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { ActivityOrb(state: context.state, size: 44).padding(.leading, 4) }
                DynamicIslandExpandedRegion(.trailing) { ActivityClock(state: context.state, stale: context.isStale).padding(.trailing, 6) }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 1) {
                        Text(context.state.title).font(.headline).lineLimit(1)
                        ActivityDetail(context: context)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) { ActivityButtons(kind: context.attributes.kind, state: context.state, stale: context.isStale).padding(.top, 6) }
            } compactLeading: {
                ActivityOrb(state: context.state, size: 22)
            } compactTrailing: {
                if context.isStale && !context.state.isFinished { Image(systemName: "questionmark").font(.caption.weight(.bold)).foregroundStyle(ActivityStyle.accent) }
                else if let symbol = context.state.endSymbol { Image(systemName: symbol).font(.caption.weight(.bold)).foregroundStyle(ActivityStyle.accent) }
                else if context.state.muted { Image(systemName: "mic.slash.fill").font(.caption).foregroundStyle(ActivityStyle.accent) }
                else { ActivityClock(state: context.state, stale: false).frame(maxWidth: 46) }
            } minimal: {
                ActivityOrb(state: context.state, size: 20)
            }
            .keylineTint(ActivityStyle.accent)
        }
    }
}

private enum ActivityStyle {
    /// Cobalt's dark-mode tint on the app's navy: these cards are always dark.
    static let accent = Color(red: 0.67, green: 0.69, blue: 1)
    static let card = Color(red: 0.035, green: 0.039, blue: 0.125)

    static func orbPhase(_ state: HermesActivityAttributes.ContentState) -> OrbPhase {
        if state.isFinished || state.muted { return .idle }
        switch state.phase {
        case "listening": return .listening
        case "speaking": return .speaking
        case "thinking", "working": return .thinking
        default: return .idle
        }
    }

    static func detailColor(_ state: HermesActivityAttributes.ContentState) -> Color {
        state.isFinished || state.phase == "paused" || state.muted ? .white.opacity(0.65) : accent
    }
}

/// The app's orb, still: Live Activities redraw only when their state changes.
private struct ActivityOrb: View {
    let state: HermesActivityAttributes.ContentState
    let size: CGFloat
    var body: some View {
        ZStack {
            OrbView(phase: ActivityStyle.orbPhase(state), animated: false).frame(width: size, height: size)
            if state.muted {
                Image(systemName: "mic.slash.fill").font(.system(size: size * 0.34, weight: .bold)).foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.4), radius: 2)
            } else if let symbol = state.endSymbol {
                Image(systemName: symbol).font(.system(size: size * 0.38, weight: .bold)).foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.4), radius: 2)
            }
        }.accessibilityLabel(state.detail)
    }
}

/// The second line. A card nobody has confirmed lately says so instead of repeating an old state.
private struct ActivityDetail: View {
    let context: ActivityViewContext<HermesActivityAttributes>
    var body: some View {
        let stale = context.isStale && !context.state.isFinished
        Text(!stale ? context.state.detail : context.attributes.kind == "call" ? "Call interrupted" : context.state.lastKnown)
            .font(.subheadline).foregroundStyle(stale ? .white.opacity(0.75) : ActivityStyle.detailColor(context.state)).lineLimit(1).minimumScaleFactor(0.8)
    }
}

private struct ActivityClock: View {
    let state: HermesActivityAttributes.ContentState
    let stale: Bool
    var body: some View {
        if let symbol = state.endSymbol {
            Image(systemName: symbol).font(.callout.weight(.semibold)).foregroundStyle(ActivityStyle.accent)
        } else if stale {
            Image(systemName: "questionmark.circle").font(.title3).foregroundStyle(.white.opacity(0.75)).accessibilityLabel("Not confirmed lately")
        } else {
            Text(state.start, style: .timer).font(.callout.monospacedDigit().weight(.medium)).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.trailing)
        }
    }
}

/// Mute and end for a call, stop for a running reply, nothing once finished.
private struct ActivityButtons: View {
    let kind: String
    let state: HermesActivityAttributes.ContentState
    var stale = false

    var body: some View {
        if stale {
            EmptyView()
        } else if kind == "call" {
            HStack(spacing: 10) {
                Button(intent: ToggleMuteIntent()) {
                    Label(state.muted ? "Unmute" : "Mute", systemImage: state.muted ? "mic.fill" : "mic.slash.fill")
                        .labelStyle(PillLabel()).background(.white.opacity(0.14), in: Capsule())
                }.buttonStyle(.plain)
                Button(intent: EndCallIntent()) {
                    Label("End call", systemImage: "phone.down.fill").labelStyle(PillLabel()).background(Color(red: 0.86, green: 0.24, blue: 0.20), in: Capsule())
                }.buttonStyle(.plain)
            }
        } else if !state.isFinished {
            Button(intent: StopReplyIntent()) {
                Label("Stop", systemImage: "stop.fill").labelStyle(PillLabel()).background(.white.opacity(0.14), in: Capsule())
            }.buttonStyle(.plain)
        }
    }
}

private struct PillLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.icon.font(.system(size: 14, weight: .semibold))
            configuration.title.font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.85)
        }.foregroundStyle(.white).frame(maxWidth: .infinity, minHeight: 42)
    }
}

private struct LockScreenActivity: View {
    let context: ActivityViewContext<HermesActivityAttributes>
    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                ActivityOrb(state: context.state, size: 50)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.title).font(.headline).foregroundStyle(.white).lineLimit(1)
                    ActivityDetail(context: context)
                }
                Spacer(minLength: 8)
                ActivityClock(state: context.state, stale: context.isStale)
            }
            ActivityButtons(kind: context.attributes.kind, state: context.state, stale: context.isStale)
        }.padding(.horizontal, 16).padding(.vertical, 14)
    }
}
