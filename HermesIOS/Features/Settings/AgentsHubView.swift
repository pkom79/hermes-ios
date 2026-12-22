import SwiftUI

/// « Gérer et créer — every Hermes profile of the active server, hidden ones included. Each opens its settings.
/// Roster: `profiles.list` (AppModel.refreshProfiles); identity: `profiles.configure`;
/// create: `profiles.create`; rename: `PATCH /api/profiles/{name}`; delete: `DELETE /api/profiles/{name}`
/// (tui_gateway/methods_profiles.py, hermes_cli/web_routers/profiles.py).
struct AgentsHubView: View {
    let app: AppModel
    @State private var search = ""
    @State private var creating = false
    @State private var deleting: AgentProfile?
    @State private var error: String?

    init(app: AppModel) { self.app = app }

    private var agents: [AgentProfile] {
        app.profiles.filter { search.isEmpty || "\($0.title) \($0.name) \($0.detail)".localizedCaseInsensitiveContains(search) }
            .sorted { ($0.pinned == true ? 0 : 1, $0.hidden == true ? 1 : 0) < ($1.pinned == true ? 0 : 1, $1.hidden == true ? 1 : 0) }
    }
    private var canAct: Bool { app.demo || app.state == .connected }

    var body: some View {
        AppList {
            AppSearchSection(text: $search, prompt: "Search profiles…")
            Section {
                ForEach(agents) { agent in
                    NavigationLink { AgentSettingsView(app: app, profile: agent.name) } label: { agentRow(agent) }
                        .swipeActions(edge: .leading) {
                            Button("Chat", systemImage: "bubble.left") { open(agent) }.tint(AppTheme.colors[1])
                            Button(agent.pinned == true ? "Detach" : "Pin", systemImage: agent.pinned == true ? "pin.slash" : "pin") {
                                presentation(agent, pinned: agent.pinned != true, hidden: agent.hidden == true)
                            }.tint(AppTheme.accent)
                        }
                        .swipeActions(edge: .trailing) {
                            if agent.name != "default" { Button("Delete", systemImage: "trash", role: .destructive) { deleting = agent } }
                            Button(agent.hidden == true ? "Show" : "Hide", systemImage: agent.hidden == true ? "eye" : "eye.slash") {
                                presentation(agent, pinned: agent.pinned == true, hidden: agent.hidden != true)
                            }
                        }
                        .disabled(!canAct)
                }
                if app.profiles.isEmpty && !app.demo && app.state != .offline {
                    SkeletonRows(count: 3)
                } else if app.profiles.isEmpty {
                    Text(app.demo ? "Connect your Hermes to manage your agents." : "No profile yet.").font(.subheadline).foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Label(app.activeConnection?.name ?? (app.demo ? "Preview" : "Hermes"), systemImage: "server.rack")
                    Spacer()
                    Text("\(app.profiles.count) \(app.profiles.count == 1 ? "profil" : "profils")")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if !app.demo && app.state != .connected { ConnectionIndicator(model: app) }
                    if let error { Text(error).foregroundStyle(AppTheme.accent) }
                    Text("Each agent is a Hermes profile: his personality, model, keys and channels belong to him.")
                }.font(.footnote)
            }
            Section {
                Button { creating = true } label: { Label("New agent", systemImage: "plus") }.disabled(app.demo || app.state != .connected)
            }
        }.modernList().navigationTitle("Manage my agents").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                AppToolbarItem(placement: .primaryAction) {
                    Button { creating = true } label: { Image(systemName: "plus") }.accessibilityLabel("New agent")
                        .disabled(app.demo || app.state != .connected)
                }
            }
            .task { await refresh() }
            .refreshable { await refresh() }
            .sheet(isPresented: $creating) { AccountsAgentCreator(app: app) }
            .appConfirm("Delete permanently \(deleting?.title ?? "") ?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
                Button("Delete agent and its data", role: .destructive) {
                    guard let agent = deleting, agent.name != "default" else { return }; deleting = nil
                    Task { do { try await app.deleteBot(agent.name) } catch { self.error = error.localizedDescription } }
                }
            } message: { Text("Hermes will remove this profile, its history, skills, keys and configuration on the server.") }
    }

    private func agentRow(_ agent: AgentProfile) -> some View {
        let unread = app.hasUnread(profile: agent.name)
        return HStack(spacing: 13) {
            AgentAvatar(name: agent.name, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(agent.title).font(.subheadline.weight(unread ? .semibold : .medium)).lineLimit(1)
                    if agent.pinned == true { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(AppTheme.accent).accessibilityLabel("Pinned") }
                    if agent.hidden == true { Image(systemName: "eye.slash").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Hidden") }
                }
                Text(["@\(agent.name)", agent.model].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if !agent.detail.isEmpty { Text(agent.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer(minLength: 0)
            if unread { Circle().fill(AppTheme.accent).frame(width: 7, height: 7).accessibilityLabel("Unread") }
            if app.profile == agent.name { Text("Active").font(.caption2.weight(.semibold)).foregroundStyle(AppTheme.accent) }
        }.padding(.vertical, 4).accessibilityIdentifier("hub-agent-" + agent.name)
    }

    private func presentation(_ agent: AgentProfile, pinned: Bool, hidden: Bool) {
        guard !app.demo else { return }
        Task {
            do { try await app.editBotPresentation(name: agent.name, title: agent.title, pinned: pinned, hidden: hidden); error = nil }
            catch { self.error = error.localizedDescription }
        }
    }

    @Environment(\.returnToChat) private var returnToChat
    private func open(_ agent: AgentProfile) {
        returnToChat?()
        Task { await app.openBot(agent) }
    }

    private func refresh() async {
        guard !app.demo, app.state == .connected else { return }
        do { try await app.refreshProfiles(); error = nil } catch { self.error = error.localizedDescription }
    }
}

/// How one agent appears in Hermes iOS (Bot Mode title, pin, visibility), plus rename and delete.
/// Role and SOUL.md live in « Mémoire et personnalité.
struct AgentIdentityView: View {
    let app: AppModel
    let name: String
    /// Pops the settings of an agent that no longer exists under this name.
    var removed: () -> Void
    @State private var title = ""
    @State private var pinned = false
    @State private var hidden = false
    @State private var loaded = false
    @State private var busy = false
    @State private var error: String?
    @State private var saved = false
    @State private var deleting = false
    @State private var renaming = false
    @State private var newName = ""
    private var agent: AgentProfile? { app.profiles.first { $0.name == name } }
    private var isCurrent: Bool { app.profile == name }

    var body: some View {
        AppForm {
            Section {
                HStack(spacing: 14) {
                    AgentAvatar(name: name, size: 52)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(agent?.title ?? name).font(.title3.weight(.medium))
                        Text("@\(name)").font(.caption.monospaced()).foregroundStyle(.secondary)
                        if let agent, !agent.model.isEmpty {
                            Text([agent.model, agent.provider].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                        if let agent, agent.skillCount > 0 { Text("\(agent.skillCount) skills").font(.caption).foregroundStyle(.secondary) }
                    }
                }.padding(.vertical, 6)
            }
            Section {
                TextField("Display name", text: $title)
                Toggle("Pin this agent", isOn: $pinned)
                Toggle("Hide Agent Lists", isOn: $hidden)
            } header: { Text("In Bot Mode") } footer: {
                Text("Choose Show hidden agents in the menu to see this agent again.").font(.footnote)
            }
            if let error { Section { Text(error).foregroundStyle(AppTheme.accent) } }
            if saved { Section { Label("Saved", systemImage: "checkmark.circle").foregroundStyle(.green) } }
            if name != "default" {
                Section {
                    Button("Rename…") { newName = name; renaming = true }.disabled(busy || app.demo || isCurrent)
                    Button("Delete this agent", role: .destructive) { deleting = true }.disabled(busy || app.demo)
                } footer: {
                    if isCurrent { Text("Open another agent to rename this one: his conversation is underway.").font(.footnote) }
                }
            } else {
                Section { } footer: { Text("Hermes is the main profile of this server. It cannot be renamed or deleted.").font(.footnote) }
            }
        }.modernList().navigationTitle("Identity").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                AppToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "In progress…" : "Save") { Task { await save() } }.disabled(busy || !loaded || app.demo)
                }
            }
            .task {
                guard !loaded, let agent else { return }
                title = agent.title; pinned = agent.pinned == true; hidden = agent.hidden == true; loaded = true
            }
            .appAlert("Rename \(agent?.title ?? name)", isPresented: $renaming) {
                TextField("New name", text: $newName).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Rename") { Task { await rename() } }
                Button("Cancel", role: .cancel) { }
            } message: { Text("Tiny letters, numbers, dashes and underscores. Hermes stops and then renames the profile and its channels.") }
            .appConfirm("Definitely remove this agent?", isPresented: $deleting) {
                Button("Delete agent and its data", role: .destructive) {
                    busy = true
                    Task {
                        do { try await app.deleteBot(name); removed() } catch { self.error = error.localizedDescription }
                        busy = false
                    }
                }
            } message: { Text("Hermes will remove this profile, its history, skills, keys and configuration on the server.") }
    }

    private func save() async {
        busy = true; error = nil; saved = false
        defer { busy = false }
        do {
            try await app.editBotPresentation(name: name, title: title.trimmingCharacters(in: .whitespaces), pinned: pinned, hidden: hidden)
            saved = true
        } catch { self.error = error.localizedDescription }
    }

    private func rename() async {
        let target = newName.trimmingCharacters(in: .whitespaces).lowercased()
        guard target != name else { return }
        guard Accounts.validProfileName(target) else { error = "Tiny letters, numbers, dashes and underscores. Must start with a letter or a number."; return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let tools = NativeToolSession(app, profile: name)
            _ = try await tools.request("/api/profiles/" + Accounts.segment(name), method: "PATCH", body: ["new_name": .string(target)])
            try await app.refreshProfiles()
            removed()
        } catch { self.error = error.localizedDescription }
    }
}

/// « Nouvel agent — blank or cloned, with the desktop/CLI create options (`profiles.create`).
private struct AccountsAgentCreator: View {
    let app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var tools: NativeToolSession
    @State private var name = ""
    @State private var detail = ""
    @State private var soul = ""
    @State private var clone = "default"
    @State private var cloneAll = false
    @State private var cloneChannels = false
    @State private var noSkills = false
    @State private var provider = ""
    @State private var model = ""
    @State private var options: [JSONValue] = []
    @State private var busy = false
    @State private var error: String?

    init(app: AppModel) {
        self.app = app
        _tools = State(initialValue: NativeToolSession(app, profile: app.profile))
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespaces).lowercased() }
    private var validName: Bool { Accounts.validProfileName(cleanName) && cleanName != "default" && !app.profiles.contains { $0.name == cleanName } }
    private var providerModels: [String] {
        options.first { $0["slug"].string == provider }?["models"].array.map { $0.string.isEmpty ? $0["id"].string : $0.string }.filter { !$0.isEmpty } ?? []
    }

    var body: some View {
        NavigationStack {
            AppForm {
                Section {
                    TextField("Profile name (e.g. researcher)", text: $name).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("His role, in a few words", text: $detail, axis: .vertical).lineLimit(2...4)
                } header: { Text("Identity") } footer: {
                    Text(!name.isEmpty && !validName ? "Tiny letters, numbers, dashes and underscores, unique on this server. Must start with a letter or a number." : "This profile will be available in all your Hermes interfaces.").font(.footnote)
                        .foregroundStyle(!name.isEmpty && !validName ? AppTheme.accent : .secondary)
                }
                Section {
                    AppPicker(title: "Configuration", selection: $clone,
                              options: [(value: "", label: "New profile")] + app.profiles.map { (value: $0.name, label: "Copy \($0.title)") })
                    if clone.isEmpty {
                        Toggle("Without integrated skills", isOn: $noSkills)
                    } else {
                        Toggle("Copy everything (memory, sessions, status)", isOn: $cloneAll)
                        Toggle("Copy also the mail channels", isOn: $cloneChannels)
                    }
                } header: { Text("Starting point") } footer: {
                    Text(clone.isEmpty
                         ? "A blank profile with built-in skills, server login identifiers and default model."
                         : cloneChannels ? "Attention: two agents cannot share the same bot. Disable the channel on either one of the two."
                         : "Copy configuration, keys, SOUL.md and skills. Mail bots are not copied.")
                }
                Section {
                    AppPicker(title: "Provider", selection: $provider,
                              options: [(value: "", label: "Inherited")] + options.map { (value: $0["slug"].string, label: $0["name"].string.isEmpty ? $0["slug"].string : $0["name"].string) })
                        .onChange(of: provider) { _, _ in model = providerModels.first ?? "" }
                    if !provider.isEmpty {
                        AppPicker(title: "Model", selection: $model,
                                  options: (providerModels.contains(model) ? [] : [(value: model, label: model.isEmpty ? "Choose" : model)]) + providerModels.map { (value: $0, label: $0) })
                    }
                } header: { Text("Model") } footer: { Text("Choose Inherit to use the model from the original profile or server.").font(.footnote) }
                Section { TextEditor(text: $soul).frame(minHeight: 140) } header: { Text("Personality · SOUL.md") } footer: { Text("Leave blank to keep the copied or default personality.").font(.footnote) }
                if let error { Section { Text(error).foregroundStyle(AppTheme.accent) } }
            }.modernList().navigationTitle("A new agent").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    AppToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
                    AppToolbarItem(placement: .confirmationAction) {
                        Button(busy ? "Creating…" : "Create") { Task { await create() } }
                            .disabled(busy || !validName || app.demo || (!provider.isEmpty && model.isEmpty))
                    }
                }
                .interactiveDismissDisabled(busy)
                .task {
                    guard !app.demo, options.isEmpty else { return }
                    options = ((try? await tools.request("/api/model/options"))?["providers"].array ?? []).filter { !$0["models"].array.isEmpty }
                }
        }.presentationBackground(AppTheme.background)
    }

    private func create() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            let extras = cloneAll || cloneChannels || noSkills || !provider.isEmpty
            if extras {
                var params: [String: JSONValue] = ["name": .string(cleanName), "description": .string(detail), "soul": .string(soul),
                                                   "share_auth": true, "no_alias": true]
                if !clone.isEmpty {
                    params["clone_from"] = .string(clone)
                    if cloneAll { params["clone_all"] = true }
                    if cloneChannels { params["clone_channels"] = true }
                } else if noSkills { params["no_skills"] = true }
                if !provider.isEmpty, !model.isEmpty { params["provider"] = .string(provider); params["model"] = .string(model) }
                _ = try await tools.request("profiles.create", body: .object(params), rpc: true)
                try await app.refreshProfiles()
            } else {
                try await app.createBot(name: cleanName, description: detail, soul: soul, clone: clone)
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
