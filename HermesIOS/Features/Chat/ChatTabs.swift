import SwiftUI

/// The four places of the app. Its own view: agent states change often and must not redraw the chat.
struct ChatTabs: View {
    let model: AppModel
    let write: () -> Void
    let present: (ChatSheet) -> Void

    var body: some View {
        let waiting = model.needsYouCount
        HStack(spacing: 0) {
            tab("Chat", "bubble.left", id: "workspace-chat", selected: true, action: write)
            tab("History", "clock.arrow.circlepath", id: "quick-history", dot: model.hasUnread(profile: model.profile)) { present(.history) }
            tab("Agents", "person.2", id: "workspace-agents", count: waiting) { present(.agents) }
            tab("Tools", "square.grid.2x2", id: "workspace-tools") { present(.menu) }
        }.padding(.top, 4)
    }

    private func tab(_ title: String, _ icon: String, id: String, selected: Bool = false, dot: Bool = false, count: Int = 0,
                     action: @escaping () -> Void) -> some View {
        Button { Haptics.select(); action() } label: { ChatTabLabel(title: title, icon: icon, dot: dot, count: count) }
            .buttonStyle(.plain).foregroundStyle(selected ? AppTheme.accent : .secondary)
            .accessibilityLabel(title)
            .accessibilityValue(count > 0 ? "\(count) \(count == 1 ? "chat needs" : "chats need") you" : dot ? "New replies" : "")
            .accessibilityAddTraits(selected ? .isSelected : []).accessibilityIdentifier(id)
    }
}

private struct ChatTabLabel: View {
    let title: String
    let icon: String
    let dot: Bool
    let count: Int
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.body).overlay(alignment: .topTrailing) { badge }
            // Icons alone at the accessibility sizes: a tab is too narrow for a whole word there.
            if !typeSize.isAccessibilitySize { Text(title).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.7) }
        }.frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
    }

    @ViewBuilder private var badge: some View {
        if count > 0 {
            Text("\(count)").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18).background(AppTheme.danger, in: Capsule()).offset(x: 13, y: -7)
        } else if dot {
            Circle().fill(AppTheme.accent).frame(width: 8, height: 8).offset(x: 6, y: -3)
        }
    }
}
