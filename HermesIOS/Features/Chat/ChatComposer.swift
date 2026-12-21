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

    private enum Phase: Equatable { case idle, preparing, recording(Date), transcribing }
    @State private var phase = Phase.idle
    @State private var operation: Task<Void, Never>?
    @State private var audio: PhoneAudio?
    @State private var sideOpen = false
    @State private var sideTarget: String?
    @State private var captureID = UUID()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var active: Bool { phase != .idle }
    private var canAsk: Bool { model.selected?.runtimeID.isEmpty == false && !model.demo }

    private func cancelRecording() {
        captureID = UUID()
        operation?.cancel()
        operation = nil
        audio?.cleanup()
        audio = nil
        phase = .idle
    }

    private func startRecording() {
        guard !active, !model.voiceActive, model.state == .connected else { return }
        let context = model.attachmentContext
        let id = UUID()
        captureID = id
        let recorder = PhoneAudio()
        #if DEBUG
        recorder.fixture = ProcessInfo.processInfo.arguments.contains("--voice-fixture") && model.activeConnection?.endpoint.baseURL.host == "127.0.0.1"
        #endif
        audio = recorder
        phase = .preparing
        attachOpen = false
        model.chatError = nil
        operation = Task { @MainActor in
            do {
                _ = try await recorder.startCapture(includePreRoll: false)
                guard id == captureID, context == model.attachmentContext else { recorder.cleanup(); return }
                recorder.listeningStarted()
                phase = .recording(Date())
            } catch {
                guard id == captureID else { return }
                cancelRecording()
                model.chatError = error.localizedDescription
            }
        }
    }

    private func finishRecording() {
        guard case .recording = phase, let recorder = audio else { return }
        let id = captureID
        let context = model.attachmentContext
        let tools = NativeToolSession(model)
        phase = .transcribing
        operation = Task { @MainActor in
            defer { if id == captureID { audio = nil; operation = nil; phase = .idle } }
            do {
                let data = try await recorder.finish()
                recorder.cleanup()
                try Task.checkCancellation()
                let api = NativeVoiceAPI { path, body, rpc in
                    try await tools.request(path, method: "POST", body: body, rpc: rpc)
                }
                let words = try await api.transcribe(data, mimeType: recorder.mimeType)
                guard id == captureID, context == model.attachmentContext else { return }
                guard !words.isEmpty else { throw RPCFailure("No speech detected. Try again.") }
                model.draft += (model.draft.last?.isWhitespace == false ? " " : "") + words
                model.draftChanged()
            } catch {
                guard id == captureID else { return }
                recorder.cleanup()
                model.chatError = error.localizedDescription
            }
        }
    }

    private func openSide(_ target: String?) {
        focused.wrappedValue = false
        attachOpen = false
        sideTarget = target
        sideOpen = true
    }

    private var toolbarTransition: AnyTransition {
        guard !reduceMotion else { return .identity }
        return .asymmetric(
            insertion: .modifier(active: ToolbarTilt(angle: -90), identity: ToolbarTilt(angle: 0)),
            removal: .modifier(active: ToolbarTilt(angle: 90), identity: ToolbarTilt(angle: 0))
        ).combined(with: .opacity)
    }

    private var dictationBar: some View {
        HStack(spacing: 4) {
            Button(action: cancelRecording) {
                Image(systemName: "xmark").font(.title3).foregroundStyle(.primary).frame(width: 44, height: 44)
            }.accessibilityLabel("Cancel dictation")
            if case .recording(let start) = phase, let audio {
                DictationWaveform(audio: audio, start: start)
            } else {
                Text(phase == .preparing ? "Preparing" : "Transcribing")
                    .font(.subheadline).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            }
            Button(action: finishRecording) {
                Group {
                    if case .recording = phase {
                        Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(.white)
                            .frame(width: 34, height: 34).background(AppTheme.blue, in: Circle())
                    } else { ProgressView().controlSize(.small) }
                }.frame(width: 44, height: 44)
            }.accessibilityLabel("Finish dictation").disabled(phase == .preparing || phase == .transcribing)
            if state.running { sendButton.disabled(model.controlBusy) }
        }.buttonStyle(.plain)
    }

    @ViewBuilder private var sideRow: some View {
        let items = model.sideQuestions[model.attachmentContext] ?? []
        if !items.isEmpty {
            HStack(spacing: 8) {
                Label("Side chats", systemImage: "bubble.left.and.bubble.right")
                    .font(.caption).foregroundStyle(.secondary).fixedSize()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(items, id: \.id) { item in
                            Button { openSide(item.id) } label: {
                                HStack(spacing: 6) {
                                    if model.transcript.sideReplies[item.id] == nil && model.sideAnswers[model.attachmentContext]?[item.id] == nil {
                                        Circle().fill(AppTheme.accent).frame(width: 6, height: 6)
                                    }
                                    Text(item.question).lineLimit(1)
                                }.font(.caption).padding(.horizontal, 11).padding(.vertical, 7)
                                    .background(Color.secondary.opacity(0.11), in: Capsule())
                                    .frame(maxWidth: 192, minHeight: 44)
                            }.buttonStyle(.plain).accessibilityLabel("Open side chat: " + item.question)
                        }
                    }.fixedSize(horizontal: true, vertical: false)
                }
            }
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
            }.font(.subheadline.weight(.medium)).frame(minHeight: 44).padding(.horizontal, 6)
        }
    }

    private var canDirect: Bool {
        !model.controlBusy && !state.sending && !active && state.attachments.isEmpty &&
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
            if !active {
                sideRow
                if state.running && model.sharedSession { turnActions }
            }
            if state.attachOpen && !active {
                AttachPanel(attached: state.attachments.count, limit: 4, choose: attach,
                            newSide: canAsk ? { openSide(nil) } : nil,
                            voice: state.voiceDisabled ? nil : { attachOpen = false; present(.voice) })
                    .transition(.scale(scale: 0.86, anchor: .bottomLeading).combined(with: .opacity))
            }
            if !active && model.draft.hasSuffix("@") {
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
                ZStack {
                    if active {
                        dictationBar.transition(toolbarTransition)
                    } else {
                        HStack(alignment: .bottom, spacing: 2) {
                            messageActions
                            TextField("Ask \(state.agentTitle)", text: $model.draft, axis: .vertical)
                                .lineLimit(1...6).font(.body).focused(focused)
                                .padding(.vertical, 8).frame(minHeight: 44)
                                .accessibilityIdentifier("chat-composer")
                            if !model.demo {
                                Button(action: startRecording) {
                                    Image(systemName: "mic")
                                        .font(.title3).foregroundStyle(Color.primary)
                                        .frame(width: 44, height: 44).contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityLabel("Start dictation")
                                    .disabled(model.voiceActive || state.sending || model.state != .connected)
                            }
                            trailingButton.disabled(model.controlBusy)
                        }.transition(toolbarTransition)
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.26), value: active)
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
            .sheet(isPresented: $sideOpen) { SideQuestionsView(target: sideTarget, model: model) }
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
    let target: String?
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let key = model.attachmentContext
        let text = Binding(get: { model.sideDrafts[key] ?? "" }, set: { model.sideDrafts[key] = $0 })
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text("Ask about the main chat without interrupting it. Each question uses the main conversation as context. Side replies stay here for this session.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        ForEach(model.sideQuestions[key] ?? [], id: \.id) { item in
                            Text(item.question).font(.headline).id(item.id)
                            if let answer = model.transcript.sideReplies[item.id] ?? model.sideAnswers[key]?[item.id] {
                                MarkdownText(text: answer.isEmpty ? "No reply returned." : answer).textSelection(.enabled)
                            } else {
                                Label("Waiting for a side reply", systemImage: "clock").font(.subheadline)
                            }
                            Divider()
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }
                .onAppear { if let id = target ?? model.sideQuestions[key]?.last?.id { proxy.scrollTo(id, anchor: .top) } }
                .onChange(of: model.sideQuestions[key]?.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .top) }
                }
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

private struct ToolbarTilt: ViewModifier {
    let angle: Double
    func body(content: Content) -> some View {
        content.rotation3DEffect(.degrees(angle), axis: (x: 1, y: 0, z: 0), perspective: 0.25)
    }
}

private struct DictationWaveform: View {
    let audio: PhoneAudio
    let start: Date
    @State private var meter = DictationMeter()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { proxy in
                let count = max(1, min(meter.levels.count, Int(proxy.size.width / 5)))
                HStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { index in
                        let level = meter.levels[meter.levels.count - count + index]
                        Capsule().fill(.primary.opacity(0.22 + level * 0.78))
                            .frame(width: 2, height: 2 + 30 * level)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: meter)
            }.frame(height: 32).accessibilityHidden(true)
            TimelineView(.periodic(from: start, by: 1)) { tick in
                Text(DictationMeter.elapsed(tick.date.timeIntervalSince(start)))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel("Recording time")
            }.fixedSize()
        }.frame(height: 44)
        .task {
            var peak = 0.0
            var duration = 0.0
            for await frame in audio.levels() {
                guard !Task.isCancelled else { return }
                peak = max(peak, frame.rms)
                duration += frame.duration
                if duration >= 0.05 {
                    meter.push(rms: peak)
                    duration = 0
                    peak = 0
                }
            }
        }
    }
}
