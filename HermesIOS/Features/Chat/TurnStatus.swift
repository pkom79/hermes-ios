import SwiftUI

/// What waits behind the current run, above the message field. The container reads the transcript on every
/// stream flush; the cards below it only redraw when one of these values changes.
struct TurnStatusContainer: View {
    let model: AppModel
    var body: some View {
        let transcript = model.transcript
        TurnStatus(model: model, agent: model.agent?.title ?? "Hermes", lost: transcript.lost, queue: transcript.visibleQueue,
                   held: transcript.queueHeld && !transcript.running, running: transcript.running,
                   busy: model.controlBusy || model.state != .connected).equatable()
    }
}

struct TurnStatus: View, Equatable {
    let model: AppModel
    let agent: String
    let lost: Transcript.Lost?
    let queue: [Transcript.Queued]
    let held: Bool
    let running: Bool
    let busy: Bool
    @State private var showsQueue = false
    @State private var discarding = false

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.model === b.model && a.agent == b.agent && a.lost == b.lost && a.queue == b.queue && a.held == b.held && a.running == b.running && a.busy == b.busy
    }

    private var waiting: String { queue.count == 1 ? "1 message is waiting." : "\(queue.count) messages are waiting." }

    var body: some View {
        Group {
            if lost != nil {
                card(agent == "Hermes" ? "Hermes restarted during this reply" : "Hermes restarted while \(agent) was working", "arrow.clockwise.circle",
                     "Some actions may already have happened. Check before asking again." + (queue.isEmpty ? "" : " " + waiting)) {
                    if !queue.isEmpty {
                        Button("Discard waiting") { discarding = true }.buttonStyle(AppBorderedButtonStyle()).accessibilityIdentifier("lost-discard")
                    }
                    Button("Continue") { Task { await model.settleLostRun(discardingQueue: false) } }
                        .buttonStyle(AppProminentButtonStyle()).accessibilityIdentifier("lost-continue")
                        .accessibilityHint(queue.isEmpty ? "Lets you send messages again" : "Sends the waiting messages")
                }.accessibilityIdentifier("lost-run")
            } else if held, !queue.isEmpty {
                card("Stopped", "pause.circle", waiting) {
                    Button("Discard") { discarding = true }.buttonStyle(AppBorderedButtonStyle()).accessibilityIdentifier("held-discard")
                    Button("Send next") { Task { await model.sendHeldQueue() } }
                        .buttonStyle(AppProminentButtonStyle()).accessibilityIdentifier("held-send")
                }.accessibilityIdentifier("held-queue")
            } else if !queue.isEmpty {
                Button { showsQueue = true } label: { queueLabel }
                    .buttonStyle(.plain).accessibilityLabel("\(queue.count) queued. Next: \(queue[0].text)").accessibilityIdentifier("queue")
            }
        }
        .sheet(isPresented: $showsQueue) { QueueSheet(model: model) }
        .appConfirm(queue.count == 1 ? "Discard the waiting message?" : "Discard \(queue.count) waiting messages?", isPresented: $discarding) {
            Button("Discard", role: .destructive) { Task { if lost == nil { await model.discardQueue() } else { await model.settleLostRun(discardingQueue: true) } } }
        } message: { Text("\(agent) hasn’t started on \(queue.count == 1 ? "it" : "them").") }
        .onChange(of: queue.isEmpty) { _, empty in if empty { showsQueue = false } }
    }

    private var queueLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.line.last.and.arrowtriangle.forward").foregroundStyle(AppTheme.accent)
            Text("\(queue.count) queued").fontWeight(.semibold)
            Text(queue.first?.text ?? "").foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            Image(systemName: "chevron.up").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        }.font(.caption).padding(.horizontal, 14).frame(minHeight: 44)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(AppTheme.line)).contentShape(Rectangle())
    }

    private func card(_ title: String, _ icon: String, _ detail: String, @ViewBuilder actions: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label(title, systemImage: icon).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }.fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(minLength: 0); actions() }.disabled(busy)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(AppTheme.accent.opacity(0.35)))
            .accessibilityElement(children: .contain)
    }
}

/// The queue, in the order Hermes will send it.
private struct QueueSheet: View {
    let model: AppModel
    @State private var editing: Transcript.Queued?
    @State private var text = ""
    @State private var busy: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let queue = model.transcript.visibleQueue
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Sent one by one when the current reply ends. An edited message moves to the end.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    ForEach(queue) { item in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(item.text).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            HStack(spacing: 18) {
                                if item.canSteer, model.transcript.running {
                                    action("Steer now", "arrow.turn.up.right", item) { await model.steerQueued(item) }
                                }
                                if item.canEdit { Button("Edit", systemImage: "pencil") { text = item.text; editing = item }.frame(minHeight: 44) }
                                Spacer(minLength: 0)
                                action("Remove", "trash", item) { await model.removeQueued(item) }.foregroundStyle(.red)
                            }.font(.caption.weight(.medium)).buttonStyle(.plain).foregroundStyle(AppTheme.accent).disabled(busy != nil || model.state != .connected)
                        }.padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 4)
                            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 18))
                            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(AppTheme.line))
                            .accessibilityElement(children: .contain).accessibilityIdentifier("queued-message")
                    }
                    if let error = model.chatError { Label(error, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(AppTheme.accent) }
                }.padding(20)
            }.background(AppTheme.background)
                .navigationTitle("Queue").navigationBarTitleDisplayMode(.inline)
                .toolbar { AppToolbarItem(placement: .topBarTrailing) { AppCloseButton { dismiss() } } }
                .appAlert("Edit message", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } }), cancel: "Cancel") {
                    TextField("Message", text: $text, axis: .vertical).lineLimit(1...8)
                    Button("Save") {
                        guard let item = editing else { return }
                        let words = text
                        busy = item.id
                        Task { await model.editQueued(item, text: words); busy = nil }
                    }.disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
        }.presentationDetents([.medium, .large]).sheetChrome()
    }

    private func action(_ title: String, _ icon: String, _ item: Transcript.Queued, _ work: @escaping () async -> Void) -> some View {
        Button { busy = item.id; Task { await work(); busy = nil } } label: { Label(title, systemImage: icon).frame(minHeight: 44).contentShape(Rectangle()) }
    }
}
