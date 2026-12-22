import SwiftUI

/// The top of the Workspace: which chats need an answer, which are working, which finished since they were last opened.
struct NowSection: View {
    let model: AppModel
    let open: (AgentBoard.Row) -> Void
    let blocked: Bool
    @State private var expanded = false
    private static let short = 4

    var body: some View {
        let rows = model.boardRows
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("NOW").font(.system(.caption2, design: .monospaced, weight: .semibold)).tracking(1.4).accessibilityAddTraits(.isHeader)
                Spacer()
                if let checked = model.board.checkedAt {
                    Text("Checked \(checked.formatted(date: .omitted, time: .shortened))").font(.caption2).accessibilityIdentifier("now-checked")
                }
            }.foregroundStyle(.secondary).padding(.bottom, 5)
            if rows.isEmpty {
                Text(model.board.checkedAt == nil ? (model.state == .connected ? "Checking your agents…" : "Shown when Hermes is connected.") : "Nothing needs you, and no agent is working.")
                    .font(.subheadline).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                Divider()
            }
            ForEach(expanded ? rows : Array(rows.prefix(Self.short))) { row in
                Button { open(row) } label: { NowRow(row: row, agent: title(row.profile), chat: chat(row), opening: model.openingProfile == row.profile).equatable() }
                    .buttonStyle(.plain).disabled(blocked).accessibilityIdentifier("now-\(row.profile)")
                Divider()
            }
            HStack {
                if rows.count > Self.short {
                    Button(expanded ? "Show less" : "Show all \(rows.count)") { expanded.toggle() }.accessibilityIdentifier("now-more")
                }
                Spacer()
                if rows.contains(where: { $0.state == .finished }) {
                    Button("Mark all as read") { model.clearFinished() }.accessibilityIdentifier("now-clear")
                }
            }.font(.subheadline.weight(.medium)).foregroundStyle(AppTheme.accent)
                .frame(minHeight: rows.count > Self.short || rows.contains { $0.state == .finished } ? 44 : 0)
        }
        .task(id: model.state == .connected) { if model.state == .connected { await model.watchBoard(fast: true) } }
        .accessibilityElement(children: .contain).accessibilityIdentifier("now")
    }

    private func title(_ profile: String) -> String { model.profiles.first { $0.name == profile }?.title ?? profile }

    /// An agent's own chat is known by the agent's name alone.
    private func chat(_ row: AgentBoard.Row) -> String {
        model.botConversations[row.profile]?.id == row.session || row.title == "Bot Chat" || row.title == title(row.profile) ? "" : row.title
    }
}

private struct NowRow: View, Equatable {
    let row: AgentBoard.Row
    let agent: String
    let chat: String
    let opening: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    nonisolated static func == (a: Self, b: Self) -> Bool { a.row == b.row && a.agent == b.agent && a.chat == b.chat && a.opening == b.opening }

    var body: some View {
        HStack(spacing: 12) {
            AgentAvatar(name: row.profile, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(agent + (chat.isEmpty ? "" : " · " + chat)).font(.subheadline.weight(.semibold)).lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                Text(detail).font(.caption).foregroundStyle(row.state == .needsYou ? AppTheme.accent : .secondary)
                    .fontWeight(row.state == .needsYou ? .semibold : .regular).lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            if opening { ProgressView().controlSize(.small) } else {
                Image(systemName: symbol).font(.body).foregroundStyle(row.state == .finished ? .secondary : AppTheme.accent)
                    .symbolEffect(.pulse, options: .repeating, isActive: row.state == .working).accessibilityHidden(true)
            }
        }.frame(minHeight: 58).contentShape(Rectangle()).accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch row.state { case .needsYou: "hand.raised.fill"; case .working: "ellipsis"; case .finished: "checkmark.circle" }
    }

    private var detail: String {
        switch row.state {
        case .needsYou: return "Needs you"
        case .working: return "Working"
        case .finished:
            let when = row.updated.map { "Finished " + $0.formatted(.relative(presentation: .named)) } ?? "Finished"
            let preview = row.preview.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            return preview.isEmpty ? when : when + " · " + preview
        }
    }
}
