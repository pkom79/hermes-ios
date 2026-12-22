import SwiftUI

/// Cobalt on the system sheet. The agent's name is on the picker and on the Send button: nothing goes out unnamed.
enum ShareStyle {
    static let blue = Color(red: 0.15, green: 0.15, blue: 0.87)
    static let accent = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.67, green: 0.69, blue: 1, alpha: 1) : UIColor(red: 0.09, green: 0.09, blue: 0.84, alpha: 1) })
    static let background = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.035, green: 0.039, blue: 0.125, alpha: 1) : UIColor(white: 0.98, alpha: 1) })
    static let surface = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.085, green: 0.09, blue: 0.19, alpha: 1) : .white })
    static let line = Color.primary.opacity(0.08)
}

struct ShareView: View {
    @Bindable var model: ShareModel

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .loading: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .unavailable:
                    ContentUnavailableView("Connect Hermes PK first", systemImage: "link", description: Text("Open Hermes PK, connect to your server, then share again."))
                case .sent: ShareSent(agent: model.agent?.name ?? "your agent", alerts: model.alerts)
                case .ready, .sending: ShareForm(model: model)
                }
            }
            .background(ShareStyle.background)
            .navigationTitle("Send to an agent").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if model.phase != .sent {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.close() } }
                }
            }
        }
        .tint(ShareStyle.accent)
        .task { await model.load() }
    }
}

private struct ShareForm: View {
    @Bindable var model: ShareModel
    @FocusState private var writing: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Agent").font(.subheadline).foregroundStyle(.secondary)
                    AgentPicker(model: model)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Message").font(.subheadline).foregroundStyle(.secondary)
                    TextField(model.files.isEmpty ? "What should this agent do?" : "What should this agent do with it?", text: $model.message, axis: .vertical)
                        .lineLimit(3...10).focused($writing).padding(14)
                        .background(ShareStyle.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(ShareStyle.line))
                        .accessibilityIdentifier("share-message")
                }
                if !model.files.isEmpty { ShareFiles(model: model) }
                if let problem = model.problem { Label(problem, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary) }
            }.padding(20).disabled(model.phase == .sending)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) { SendBar(model: model) }
    }
}

private struct AgentPicker: View {
    @Bindable var model: ShareModel
    var body: some View {
        Menu {
            Picker("Agent", selection: $model.agent) {
                ForEach(model.choices) { Text($0.label).tag(Optional($0)) }
            }
        } label: {
            HStack {
                Text(model.agent?.label ?? "Choose an agent").font(.body.weight(.semibold)).foregroundStyle(.primary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(ShareStyle.accent)
            }
            .padding(.horizontal, 14).frame(minHeight: 50)
            .background(ShareStyle.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(ShareStyle.line))
        }
        .accessibilityLabel("Agent").accessibilityValue(model.agent?.label ?? "None").accessibilityIdentifier("share-agent")
    }
}

private struct ShareFiles: View {
    let model: ShareModel
    var body: some View {
        VStack(spacing: 0) {
            ForEach(model.files) { file in
                HStack(spacing: 12) {
                    Image(systemName: file.isImage ? "photo" : "doc").foregroundStyle(ShareStyle.accent).frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                        Text(Int64(file.size), format: .byteCount(style: .file)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Remove \(file.name)", systemImage: "xmark") { model.remove(file) }
                        .labelStyle(.iconOnly).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).frame(width: 44, height: 44)
                }.padding(.leading, 14).padding(.vertical, 4)
                if file.id != model.files.last?.id { Divider().padding(.leading, 50) }
            }
        }
        .background(ShareStyle.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(ShareStyle.line))
    }
}

private struct SendBar: View {
    let model: ShareModel
    var body: some View {
        VStack(spacing: 10) {
            if let failure = model.failure {
                Label(failure, systemImage: "exclamationmark.triangle").font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("share-failure")
            }
            Button { model.send() } label: {
                HStack(spacing: 8) {
                    if model.phase == .sending { ProgressView().tint(.white) }
                    Text(model.phase == .sending ? "Sending…" : "Send to \(model.agent?.name ?? "an agent")").font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                }
                .foregroundStyle(.white).frame(maxWidth: .infinity, minHeight: 50)
                .background(ShareStyle.blue.opacity(model.canSend || model.phase == .sending ? 1 : 0.4), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain).disabled(!model.canSend).accessibilityIdentifier("share-send")
        }.padding(.horizontal, 20).padding(.vertical, 12).background(ShareStyle.background)
    }
}

private struct ShareSent: View {
    let agent: String
    let alerts: Bool
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 52)).foregroundStyle(ShareStyle.accent)
            Text("Sent to \(agent)").font(.title3.weight(.semibold))
            Text(alerts ? "You’ll get an alert with the reply." : "The reply will be in Hermes PK.").font(.subheadline).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}
