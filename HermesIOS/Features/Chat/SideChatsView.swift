import SwiftUI

/// The side chats of the open conversation, saved on this iPhone.
struct SideChatsView: View {
    let target: String?
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    private var canAsk: Bool { model.state == .connected && !model.sideDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let items = model.sideChats
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Ask about this chat without interrupting it. The answer stays here, not in the conversation.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        ForEach(items) { item in SideChatRow(item: item, model: model).id(item.id) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
                .onAppear { if let id = target ?? items.last?.id { proxy.scrollTo(id, anchor: .top) } }
                .onChange(of: items.last?.id) { _, id in if let id { withAnimation { proxy.scrollTo(id, anchor: .top) } } }
            }
            .background(AppTheme.background)
            .safeAreaInset(edge: .bottom, spacing: 0) { field }
            .navigationTitle("Side chats").navigationBarTitleDisplayMode(.inline)
            .toolbar { AppToolbarItem(placement: .topBarTrailing) { AppCloseButton(label: "Close side chats") { dismiss() } } }
        }
        .sheetChrome()
        .onAppear { model.markSideChatsRead(); if items.isEmpty { focused = true } }
        // A reply that lands while this is open has been seen.
        .onChange(of: model.unreadSideChats) { _, count in if count > 0 { model.markSideChatsRead() } }
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.state != .connected {
                Text("Side questions need a connection. Your question is saved.").font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 4) {
                TextField("Ask a side question", text: $model.sideDraft, axis: .vertical).lineLimit(1...5).focused($focused)
                    .padding(.vertical, 11).padding(.leading, 14).accessibilityIdentifier("side-question")
                Button { Task { await model.askSideQuestion() } } label: {
                    Image(systemName: "arrow.up").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 36, height: 36).background(canAsk ? AppTheme.blue : Color.secondary.opacity(0.28), in: Circle())
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(!canAsk).accessibilityLabel("Ask side question").accessibilityIdentifier("ask-side-question")
            }.background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(AppTheme.line))
        }.padding(.horizontal, 16).padding(.vertical, 10).barBackground()
    }
}

private struct SideChatRow: View {
    let item: SideChat
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.question).font(.subheadline.weight(.semibold)).textSelection(.enabled)
            switch item.state {
            case .sending: ProgressView("Asking…").font(.caption)
            case .waiting: ProgressView("Waiting for the reply…").font(.caption)
            case .answered:
                MarkdownText(text: item.answer?.isEmpty == false ? item.answer! : "Hermes returned an empty reply.").textSelection(.enabled)
            case .lost: problem("The connection dropped before the reply arrived.")
            case .failed: problem("Hermes didn’t take this question.")
            }
            HStack {
                Text(item.askedAt, format: Calendar.current.isDateInToday(item.askedAt) ? .dateTime.hour().minute() : .dateTime.day().month(.abbreviated).hour().minute())
                Spacer()
                if !item.isOpen {
                    Button { model.removeSideChat(item) } label: { Text("Remove").frame(minHeight: 44) }.buttonStyle(.plain)
                }
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 16).padding(.top, 16).padding(.bottom, item.isOpen ? 16 : 4).frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(AppTheme.line))
            .accessibilityElement(children: .contain).accessibilityIdentifier("side-chat-\(item.state.rawValue)")
    }

    private func problem(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(text).font(.caption).foregroundStyle(.secondary)
            Button("Ask again") { Task { await model.askAgain(item) } }.buttonStyle(AppBorderedButtonStyle()).disabled(model.state != .connected)
        }
    }
}
