import SwiftUI

// Cards for Hermes server→client requests. Payload = the request params plus `rpc_id`,
// `rpc_method` and `event_type` ("<method>.request") added by the app (see ServerRequests).
// Each card is Equatable on its payload so stream flushes never re-render it.

/// approval: {request_id, command, description, choices: [once|session|always|deny],
/// allow_permanent?, allow_session?, smart_denied?, tool_name?, created_at?, deadline_at?}
struct ApprovalCard: View, Equatable {
    let payload: JSONValue
    let agent: String
    let model: AppModel
    @State private var persistent = false
    @State private var busy = false
    @State private var lapsed = false
    @State private var expanded = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model && lhs.payload == rhs.payload && lhs.agent == rhs.agent }

    private var choices: [JSONValue] { payload["choices"].array }
    /// The smart evaluation refused the command: the owner may only override it once.
    private var smartDenied: Bool { payload["smart_denied"].bool }
    private var allowsSession: Bool { choices.contains("session") && !smartDenied && payload["allow_session"] != .bool(false) }
    private var allowsAlways: Bool { choices.contains("always") && !smartDenied && payload["allow_permanent"] != .bool(false) }
    private var command: String { payload["command"].string }
    private var deadline: Date? { payload["deadline_at"].double > 0 ? Date(timeIntervalSince1970: payload["deadline_at"].double) : nil }
    private var isLong: Bool { command.count > 360 || command.split(separator: "\n", omittingEmptySubsequences: false).count > 8 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Label(command.isEmpty ? "\(agent) needs your approval" : "\(agent) wants to run a command", systemImage: "hand.raised")
                    .font(.headline).fixedSize(horizontal: false, vertical: true)
                if let deadline { countdown(to: deadline) }
            }
            if !command.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(command).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                        .lineLimit(isLong && !expanded ? 8 : nil).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("approval-command")
                    if isLong {
                        Button(expanded ? "Show less" : "Show the whole command") { expanded.toggle() }
                            .font(.caption.weight(.medium)).foregroundStyle(AppTheme.accent).frame(minHeight: 44)
                    }
                }.padding(12).background(AppTheme.background, in: RoundedRectangle(cornerRadius: 12))
            }
            if !payload["description"].string.isEmpty {
                Text(payload["description"].string).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if smartDenied {
                Label("Hermes’ own check advised against this command. You can only allow it once.", systemImage: "exclamationmark.shield")
                    .font(.subheadline).foregroundStyle(AppTheme.accent).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button { answer("deny") } label: { Text("Deny").frame(maxWidth: .infinity) }
                    .buttonStyle(AppBorderedButtonStyle()).accessibilityIdentifier("approval-deny")
                if choices.contains(.string("once")) {
                    Button { answer("once") } label: { Text("Allow once").frame(maxWidth: .infinity) }
                        .buttonStyle(AppProminentButtonStyle()).accessibilityIdentifier("approval-allow")
                }
            }.disabled(busy || lapsed)
            if allowsSession || allowsAlways {
                AppMenu {
                    if allowsSession { AppMenuButton("Allow for the rest of this chat") { answer("session") } }
                    if allowsAlways { AppMenuButton("Always allow this for \(agent)…") { persistent = true } }
                } label: {
                    HStack(spacing: 4) { Text("More options"); Image(systemName: "chevron.down").font(.caption2.weight(.semibold)) }
                        .font(.subheadline.weight(.medium)).foregroundStyle(AppTheme.accent).frame(minHeight: 44)
                }.buttonStyle(.plain).disabled(busy || lapsed)
            }
        }.hermesCard()
            .accessibilityElement(children: .contain).accessibilityIdentifier("approval-card")
            .task(id: payload["deadline_at"].double) {
                guard let deadline else { return }
                // A moment later than the countdown: the clocks of the phone and the server differ slightly.
                do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow + 2))); lapsed = true } catch { }
            }
            .appConfirm("Always allow this for \(agent)?", isPresented: $persistent) {
                Button("Always allow") { answer("always") }
            } message: { Text("\(agent) won’t ask again for commands like this one. You can change this in Approvals.") }
    }

    private func countdown(to deadline: Date) -> some View {
        let start = payload["created_at"].double > 0 ? Date(timeIntervalSince1970: payload["created_at"].double) : deadline.addingTimeInterval(-3600)
        return Group {
            if lapsed { Text("Time is up. Nothing was approved.") }
            else { Text("\(Text(timerInterval: min(start, deadline)...deadline, countsDown: true)) left. If time runs out, nothing is approved.").monospacedDigit() }
        }.font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func answer(_ choice: String) { busy = true; Task { await model.answerApproval(choice, request: payload); busy = false } }
}

/// What is left of a request nobody answered in time.
struct ExpiredApprovalCard: View {
    let command: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "clock.badge.xmark").foregroundStyle(.secondary).padding(.top, 2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Expired. Nothing was approved.").font(.subheadline.weight(.semibold))
                if !command.isEmpty { Text(command).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) { Image(systemName: "xmark").font(.caption.weight(.semibold)).frame(width: 44, height: 44).contentShape(Rectangle()) }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss").padding(.vertical, -10)
        }.padding(16).background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(AppTheme.line))
            .accessibilityElement(children: .contain).accessibilityIdentifier("approval-expired")
    }
}

/// sudo: {command} · secret: {env_var, prompt, metadata?} · vault.code: {site?, hint?}
/// · vault.unlock_prompt: {backend, display_name}. All are answered with one value ("" declines).
struct CredentialCard: View, Equatable {
    let payload: JSONValue
    let agent: String
    let model: AppModel
    @State private var value = ""
    @State private var busy = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model && lhs.payload == rhs.payload && lhs.agent == rhs.agent }

    private enum Kind { case sudo, secret, verificationCode, vaultUnlock }

    private var kind: Kind {
        var method = payload["rpc_method"].string
        if method.isEmpty {
            let event = payload["event_type"].string
            method = event.hasSuffix(".request") ? String(event.dropLast(".request".count)) : event
        }
        switch method {
        case "sudo": return .sudo
        case "vault.code": return .verificationCode
        case "vault.unlock_prompt": return .vaultUnlock
        default: return .secret
        }
    }

    var body: some View {
        let kind = kind
        VStack(alignment: .leading, spacing: 14) {
            switch kind {
            case .sudo:
                Label("\(agent) needs the administrator password", systemImage: "key").font(.headline)
                if !payload["command"].string.isEmpty {
                    Text(payload["command"].string).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
                prompt
            case .secret:
                Label("\(agent) needs a private value", systemImage: "key").font(.headline)
                prompt
                if !payload["env_var"].string.isEmpty {
                    Text(payload["env_var"].string).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        .textSelection(.enabled).accessibilityLabel("Variable \(payload["env_var"].string)")
                }
            case .verificationCode:
                Label("\(agent) needs a verification code", systemImage: "number").font(.headline)
                if !payload["site"].string.isEmpty { Text("For \(payload["site"].string)").font(.caption).foregroundStyle(.secondary) }
                if !payload["hint"].string.isEmpty { Text(payload["hint"].string).font(.caption).foregroundStyle(.secondary) }
            case .vaultUnlock:
                Label("\(agent) needs a vault unlocked", systemImage: "lock.open").font(.headline)
                let name = payload["display_name"].string.isEmpty ? payload["backend"].string : payload["display_name"].string
                if !name.isEmpty { Text(name).font(.caption).foregroundStyle(.secondary) }
            }
            if kind == .verificationCode {
                TextField("Code", text: $value).textFieldStyle(AppFieldStyle())
                    .textContentType(.oneTimeCode).textInputAutocapitalization(.never).autocorrectionDisabled()
            } else {
                SecureField(kind == .sudo ? "Administrator password" : kind == .vaultUnlock ? "Vault password" : "Value", text: $value)
                    .textFieldStyle(AppFieldStyle())
            }
            HStack {
                Button("Cancel") { respond("") }.buttonStyle(AppBorderedButtonStyle())
                Spacer()
                Button("Send") { respond(value) }.buttonStyle(AppProminentButtonStyle()).disabled(value.isEmpty)
            }.disabled(busy)
            Text("Sent straight to Hermes. Not saved on this iPhone.").font(.caption2).foregroundStyle(.secondary)
        }.hermesCard()
    }

    @ViewBuilder private var prompt: some View {
        if !payload["prompt"].string.isEmpty { Text(payload["prompt"].string).font(.caption).foregroundStyle(.secondary) }
    }

    private func respond(_ text: String) {
        busy = true
        Task { if await model.answerCredential(text, request: payload) { value = "" }; busy = false }
    }
}

/// clarify: {questions: [{qid, question, choices?, multi_select}], answers?}. Every question is
/// answered on its own with `clarify.lock` (qid); the last lock resolves the request.
struct ClarificationCard: View, Equatable {
    let payload: JSONValue
    let agent: String
    let model: AppModel
    @State private var answers: [String: String] = [:]
    @State private var selections: [String: Set<String>] = [:]
    @State private var busy = false
    @State private var answered = Set<String>()

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model && lhs.payload == rhs.payload && lhs.agent == rhs.agent }

    struct Question: Identifiable {
        let id: String
        let question: String
        let choices: [String]
        let multiSelect: Bool
    }

    /// Questions not yet answered according to the payload (`answers` replays accepted locks,
    /// including skipped ones as null).
    static func pendingQuestions(_ payload: JSONValue) -> [Question] {
        let locked = payload["answers"].object
        return payload["questions"].array.compactMap { q -> Question? in
            let qid = q["qid"].string, text = q["question"].string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !qid.isEmpty, !text.isEmpty, locked[qid] == nil else { return nil }
            return Question(id: qid, question: text, choices: q["choices"].array.map(\.string).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }, multiSelect: q["multi_select"].bool)
        }
    }

    static func hasPendingQuestions(_ payload: JSONValue) -> Bool { !pendingQuestions(payload).isEmpty }

    var body: some View {
        let visible = Self.pendingQuestions(payload).filter { !answered.contains($0.id) }
        // Locally answered questions disappear at once; no empty card while the sync catches up.
        if !visible.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Label("\(agent) has a question", systemImage: "bubble.left.and.text.bubble.right").font(.headline)
                ForEach(visible) { question($0) }
                Button("Skip") {
                    busy = true
                    Task { _ = await model.dismissClarification(request: payload); busy = false }
                }.font(.subheadline.weight(.medium)).foregroundStyle(AppTheme.accent).frame(minHeight: 44).disabled(busy)
            }.hermesCard()
        }
    }

    @ViewBuilder private func question(_ q: Question) -> some View {
        Text(q.question).font(.subheadline)
        let key = q.id
        ForEach(q.choices, id: \.self) { choice in
            Button {
                if q.multiSelect {
                    if selections[key, default: []].contains(choice) { selections[key]?.remove(choice) }
                    else { selections[key, default: []].insert(choice) }
                } else { respond(choice, to: q) }
            } label: {
                HStack {
                    Text(choice).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    if selections[key, default: []].contains(choice) { Image(systemName: "checkmark") }
                }.padding(.vertical, 8)
            }.buttonStyle(AppBorderedButtonStyle()).disabled(busy)
        }
        HStack {
            TextField("Your answer…", text: Binding(get: { answers[key] ?? "" }, set: { answers[key] = $0 }), axis: .vertical).lineLimit(1...5).textFieldStyle(AppFieldStyle())
            Button {
                let selected = q.choices.filter { selections[key, default: []].contains($0) }
                respond((selected + [answers[key] ?? ""]).filter { !$0.isEmpty }.joined(separator: ", "), to: q)
            } label: { Image(systemName: "arrow.up.circle.fill").font(.title).foregroundStyle(AppTheme.accent).frame(width: 44, height: 44) }
                .accessibilityLabel("Reply")
                .disabled(((answers[key] ?? "").isEmpty && selections[key, default: []].isEmpty) || busy)
        }
    }

    private func respond(_ text: String, to q: Question) {
        busy = true
        Task {
            if await model.answerClarification(text, request: payload, qid: q.id) {
                answered.insert(q.id)
                answers[q.id] = ""; selections[q.id] = []
            }
            busy = false
        }
    }
}
