import SwiftUI

/// Everything the composer shows that does not come from the draft itself.
struct ComposerState: Equatable {
    var running = false
    var canSend = false
    var sending = false
    var importing = false
    var attachments: [DraftAttachment] = []
    var chatError: String?
    var hasUnread = false
    var agentName = "default"
    var agentTitle = "Hermes"
    var voiceDisabled = false
    var attachDisabled = false
    var attachOpen = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.running == rhs.running && lhs.canSend == rhs.canSend && lhs.sending == rhs.sending
            && lhs.importing == rhs.importing && lhs.chatError == rhs.chatError && lhs.hasUnread == rhs.hasUnread
            && lhs.agentName == rhs.agentName && lhs.agentTitle == rhs.agentTitle
            && lhs.voiceDisabled == rhs.voiceDisabled && lhs.attachDisabled == rhs.attachDisabled && lhs.attachOpen == rhs.attachOpen
            && lhs.attachments.map(\.id) == rhs.attachments.map(\.id) && lhs.attachments.map(\.name) == rhs.attachments.map(\.name)
    }
}

/// Reads the model (including `transcript.running` through `canSend`) and passes values down.
/// The composer below re-renders on typing or when one of these values flips, never per token.
struct ChatComposerContainer: View {
    let model: AppModel
    var focused: FocusState<Bool>.Binding
    @Binding var attachOpen: Bool
    let present: (ChatSheet) -> Void
    let attach: (AttachChoice) -> Void
    let willSend: () -> Void

    var body: some View {
        let running = model.transcript.running
        let attachments = model.attachments
        let state = ComposerState(
            running: running,
            canSend: model.canSend,
            sending: model.sending,
            importing: model.importingAttachments,
            attachments: attachments,
            chatError: model.chatError,
            hasUnread: model.hasUnread(profile: model.profile),
            agentName: model.agent?.name ?? "default",
            agentTitle: model.agent?.title ?? "Hermes",
            voiceDisabled: model.sending || model.opening || running || (!model.demo && model.state != .connected),
            attachDisabled: model.sending || model.importingAttachments || attachments.count >= 4,
            attachOpen: attachOpen
        )
        ChatComposer(model: model, state: state, focused: focused, attachOpen: $attachOpen, present: present,
                     attach: attach, willSend: willSend).equatable()
    }
}

struct ChatComposer: View, Equatable {
    @Bindable var model: AppModel
    let state: ComposerState
    var focused: FocusState<Bool>.Binding
    @Binding var attachOpen: Bool
    let present: (ChatSheet) -> Void
    let attach: (AttachChoice) -> Void
    let willSend: () -> Void

    @State private var audio = PhoneAudio()
    @State private var recording = false
    @State private var processing = false
    @State private var sideOpen = false
    @State private var captureID = UUID()
    @Environment(\.scenePhase) private var scenePhase

    private func cancelRecording() {
        guard recording || processing else { return }
        captureID = UUID()
        audio.cleanup()
        recording = false
        processing = false
    }

    @MainActor private func dictate() async {
        guard !processing else { return }
        let context = model.attachmentContext
        let id = captureID
        processing = true
        defer { if id == captureID { processing = false } }
        do {
            if recording {
                recording = false
                let tools = NativeToolSession(model)
                let data = try await audio.finish()
                audio.cleanup()
                let api = NativeVoiceAPI { path, body, rpc in
                    try await tools.request(path, method: "POST", body: body, rpc: rpc)
                }
                let words = try await api.transcribe(data, mimeType: audio.mimeType)
                guard captureID == id, context == model.attachmentContext else { return }
                guard !words.isEmpty else { throw RPCFailure("No speech detected. Try again.") }
                model.draft += (model.draft.isEmpty ? "" : " ") + words
                model.draftChanged()
            } else {
                _ = try await audio.startCapture(includePreRoll: false)
                guard captureID == id, context == model.attachmentContext else { audio.cleanup(); return }
                recording = true
            }
        } catch {
            guard id == captureID else { return }
            audio.cleanup()
            recording = false
            model.chatError = error.localizedDescription
        }
    }

    private var turnActions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 16) {
                if state.running && model.sharedSession {
                    Button { Task { await model.directTurn(steer: false) } } label: {
                        Label("Queue", systemImage: "text.badge.plus")
                    }.accessibilityHint("Send after this run finishes")
                        .disabled(!canDirect)
                    Button { Task { await model.directTurn(steer: true) } } label: {
                        Label("Steer", systemImage: "arrow.turn.up.right")
                    }.accessibilityHint("Guide the current run")
                        .disabled(!canDirect || model.transcript.executionGeneration == nil)
                }
                if let chat = model.selected, !chat.runtimeID.isEmpty, !model.demo {
                    Button { focused.wrappedValue = false; sideOpen = true } label: {
                        Label("Side chat", systemImage: "bubble.left.and.bubble.right")
                    }.disabled(recording || processing)
                }
                if !state.running && showsSend {
                    Button { present(.voice) } label: { Label("Voice", systemImage: "waveform") }
                        .disabled(state.voiceDisabled || recording || processing)
                }
            }.font(.subheadline.weight(.medium)).frame(minHeight: 44).padding(.horizontal, 6)
        }
    }

    private var canDirect: Bool {
        !model.controlBusy && !state.sending && !recording && !processing && state.attachments.isEmpty &&
        model.state == .connected && !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }


    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.state == rhs.state }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.transcript.queuedMessages.isEmpty {
                Menu {
                    ForEach(Array(model.transcript.queuedMessages.enumerated()), id: \.offset) { entry in
                        Text(entry.element)
                    }
                } label: {
                    Label("\(model.transcript.queuedMessages.count) queued", systemImage: "list.bullet")
                        .font(.caption.weight(.medium)).padding(.horizontal, 6)
                }
            }
            if recording {
                HStack {
                    Label("Listening…", systemImage: "waveform").foregroundStyle(.red)
                    Spacer()
                    Button("Cancel") { cancelRecording() }
                }.font(.subheadline).padding(.horizontal, 10)
            } else if processing { ProgressView("Processing voice…").font(.caption) }
            else if model.selected != nil || showsSend { turnActions }
            if state.attachOpen {
                AttachPanel(attached: state.attachments.count, limit: 4, choose: attach)
                    .transition(.scale(scale: 0.86, anchor: .bottomLeading).combined(with: .opacity))
            }
            if model.draft.hasSuffix("@") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.profiles) { agent in
                            Button { model.draft += agent.name + " " } label: {
                                HStack(spacing: 7) { AgentAvatar(name: agent.name, size: 24); Text(agent.title).font(.caption) }
                                    .padding(8).background(AppTheme.surface, in: Capsule())
                            }
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                if !state.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(state.attachments) { item in
                                HStack(spacing: 7) {
                                    Image(systemName: item.isImage ? "photo" : "doc")
                                    Text(item.name).lineLimit(1).frame(maxWidth: 140)
                                    Button { model.removeAttachment(item) } label: {
                                        Image(systemName: "xmark").frame(width: 32, height: 44)
                                    }.disabled(state.sending).accessibilityLabel("Remove \(item.name)")
                                }.font(.caption).padding(.leading, 12).background(AppTheme.background, in: RoundedRectangle(cornerRadius: 14))
                            }
                        }
                    }.padding(.horizontal, 4).accessibilityIdentifier("pending-attachments")
                }
                if state.importing { ProgressView("Add…").font(.caption).padding(8) }
                if let error = state.chatError {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle").padding(.top, 12)
                        Text(error).font(.caption).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
                        Button { model.chatError = nil } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                            .accessibilityLabel("Close Message")
                    }.foregroundStyle(AppTheme.accent).padding(.leading, 8).accessibilityIdentifier("chat-error")
                }
                HStack(alignment: .bottom, spacing: 2) {
                    messageActions
                    TextField("Ask \(state.agentTitle)", text: $model.draft, axis: .vertical)
                        .lineLimit(1...6).font(.body).focused(focused)
                        .padding(.vertical, 8).frame(minHeight: 44)
                        .accessibilityIdentifier("chat-composer")
                    if !model.demo {
                        Button { Task { await dictate() } } label: {
                            Image(systemName: recording ? "checkmark.circle.fill" : "mic")
                                .font(.title3).foregroundStyle(recording ? Color.red : AppTheme.accent)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(recording ? "Finish dictation" : "Dictate message")
                            .disabled(processing || (!recording && (model.voiceActive || state.sending || model.state != .connected)))
                    }
                    trailingButton.disabled(recording || processing || model.controlBusy)
                }
            }.padding(.horizontal, 6).padding(.vertical, 4)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(AppTheme.line))
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [.blue, .purple, .pink, .yellow], startPoint: .leading, endPoint: .trailing)
                        .frame(height: 2).padding(.horizontal, 15).accessibilityHidden(true)
                }
                .shadow(color: .black.opacity(0.05), radius: 8, y: 3)
                .animation(.spring(response: 0.32, dampingFraction: 0.82), value: showsSend)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("composer-surface")
        }.padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 8).frame(maxWidth: 750).frame(maxWidth: .infinity)
            .animation(.spring(response: 0.34, dampingFraction: 0.8), value: state.attachOpen)
            .sheet(isPresented: $sideOpen) { SideQuestionsView(model: model) }
            .onChange(of: model.attachmentContext) { _, _ in cancelRecording(); sideOpen = false }
            .onChange(of: scenePhase) { _, phase in if phase == .background { cancelRecording() } }
            .onDisappear { cancelRecording() }
            .onChange(of: model.draft) { _, _ in model.draftChanged() }
    }

    private var messageActions: some View {
        Button { Haptics.select(); attachOpen.toggle() } label: {
            Image(systemName: "plus").font(.system(size: 19, weight: .light))
                .foregroundStyle(state.attachOpen ? AppTheme.accent : .secondary)
                .rotationEffect(.degrees(state.attachOpen ? 45 : 0))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(state.attachDisabled && state.attachments.count < 4)
            .accessibilityLabel(state.attachOpen ? "Close Attachments" : "Add Attachment").accessibilityIdentifier("message-actions")
    }

    /// Voice while the field is empty; send (or stop) as soon as there is something to send or a reply is running.
    private var showsSend: Bool {
        state.running || state.sending || !state.attachments.isEmpty || !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder private var trailingButton: some View {
        if showsSend { sendButton.transition(.scale(scale: 0.6).combined(with: .opacity)) }
        else { voiceButton.transition(.scale(scale: 0.6).combined(with: .opacity)) }
    }

    private var voiceButton: some View {
        Button { Haptics.select(); present(.voice) } label: {
            Image(systemName: "waveform").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 40, height: 40).background(AppTheme.blue, in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Voice conversation").accessibilityIdentifier("voice-mode")
            .disabled(state.voiceDisabled).opacity(state.voiceDisabled ? 0.45 : 1)
    }

    private var sendButton: some View {
        Button {
            Task {
                // Read live state at tap time rather than the last rendered value.
                if state.running { if model.transcript.running { await model.interrupt() } }
                else if model.transcript.running { return }
                else { Haptics.send(); willSend(); await model.send() }
            }
        } label: {
            Image(systemName: state.running ? "stop.fill" : "arrow.up")
                .font(.system(size: state.running ? 13 : 18, weight: .semibold))
                .foregroundStyle(.white).frame(width: 40, height: 40)
                .background(state.canSend || state.running ? AppTheme.blue : Color.secondary.opacity(0.28), in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!state.canSend && !state.running)
            .accessibilityLabel(state.running ? "Stop generating" : "Send")
            .accessibilityIdentifier("send-message")
    }
}

private struct SideQuestionsView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let key = model.attachmentContext
        let text = Binding(get: { model.sideDrafts[key] ?? "" }, set: { model.sideDrafts[key] = $0 })
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Ask about the main chat without interrupting it. Each question uses the main conversation as context. Side replies stay here for this session.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    ForEach(model.sideQuestions[key] ?? [], id: \.id) { item in
                        Text(item.question).font(.headline)
                        if let answer = model.transcript.sideReplies[item.id] ?? model.sideAnswers[key]?[item.id] {
                            MarkdownText(text: answer.isEmpty ? "No reply returned." : answer).textSelection(.enabled)
                        } else {
                            Label("Waiting for a side reply", systemImage: "clock").font(.subheadline)
                        }
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    TextField("Ask a side question", text: text, axis: .vertical).lineLimit(1...5)
                    Button { Task { await model.askSideQuestion() } } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.title).frame(width: 44, height: 44)
                    }.accessibilityLabel("Ask side question")
                        .disabled(model.controlBusy || model.state != .connected || text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding(.horizontal).background(.bar)
            }
            .navigationTitle("Side chat").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .alert("Side chat", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
                Button("OK") { model.notice = nil }
            } message: { Text(model.notice ?? "") }
        }
    }
}
