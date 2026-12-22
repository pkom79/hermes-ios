import SwiftUI
import Observation

private struct GroupCache: Codable, Sendable {
    var rooms: [JSONValue] = []
    var events: [String: [JSONValue]] = [:]
    var cursors: [String: Int] = [:]
    var drafts: [String: String] = [:]
    var pending: [String: JSONValue] = [:]
}

@MainActor @Observable
private final class GroupModel {
    let connectionID: UUID
    let app: AppModel
    var data = GroupCache()
    var supported = false
    var error: String?
    var busy = false
    var states: [String: JSONValue] = [:]
    @ObservationIgnored private let cache = LocalCache()
    init(app: AppModel, connectionID: UUID) { self.app = app; self.connectionID = connectionID }
    func boot() async {
        data = await cache.read(GroupCache.self, key: connectionID.uuidString + "-groups") ?? GroupCache()
        do {
            let capabilities = try await call("groups.capabilities")
            supported = capabilities["driver"].bool && capabilities["methods"].array.contains("groups.send")
            guard supported else { error = "This server does not yet expose native groups. Update Hermes and restart hermes serve."; return }
            try await refreshRooms()
        } catch { self.error = error.localizedDescription }
    }
    func call(_ method: String, _ params: JSONValue = [:]) async throws -> JSONValue {
        try await app.groupRequest(method, params: params, connectionID: connectionID)
    }
    func refreshRooms() async throws {
        var rows: [JSONValue] = []
        var offset = 0
        repeat {
            let result = try await call("groups.list", ["limit": 100, "offset": .number(Double(offset))])
            rows += result["rooms"].array
            if result["next_offset"].isNull { break }
            offset = result["next_offset"].int
        } while offset < 1000
        data.rooms = rows
        await save()
    }
    func create(name: String, members: [AgentProfile], id: String) async throws {
        _ = try await call("groups.create", ["room_id": .string(id), "name": .string(name), "members": .array(members.map {
            ["member_id": .string($0.name), "profile": .string($0.name), "handle": .string($0.name), "display_name": .string($0.title)]
        })])
        try await refreshRooms()
    }
    func refresh(_ room: String) async {
        do {
            states[room] = try await call("groups.state", ["room_id": .string(room)])
            var pages = 0
            var changed = false
            repeat {
                let result = try await call("groups.log", ["room_id": .string(room), "since_seq": .number(Double(data.cursors[room] ?? 0)), "limit": 100])
                var known = Set((data.events[room] ?? []).map { $0["event_id"].string })
                let incoming = result["events"].array.filter { known.insert($0["event_id"].string).inserted }
                data.events[room, default: []].append(contentsOf: incoming)
                if !incoming.isEmpty || data.cursors[room] != result["cursor"].int { changed = true }
                data.cursors[room] = result["cursor"].int
                pages += 1
                if !result["has_more"].bool { break }
            } while pages < 20
            // The room is polled every couple of seconds: write the cache only when something arrived.
            if changed { await save() }
        } catch { self.error = error.localizedDescription }
    }
    func send(_ room: String, text: String) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // Unlike prompt.submit, the official groups API has durable idempotent event IDs.
        let pending = data.pending[room] ?? ["room_id": .string(room), "event_id": .string(UUID().uuidString), "payload": ["text": .string(text), "thread_id": .string(UUID().uuidString)]]
        data.pending[room] = pending
        await save()
        do {
            _ = try await call("groups.send", pending)
            data.pending.removeValue(forKey: room); data.drafts[room] = ""
            await refresh(room)
        } catch { self.error = "Sending on hold. Try again uses the same ID and does not create duplicates. \(error.localizedDescription)" }
        await save()
    }
    func stop(_ room: String) async {
        do { _ = try await call("groups.stop", ["room_id": .string(room), "cancel_id": .string(UUID().uuidString)]) }
        catch { self.error = error.localizedDescription }
    }
    func action(_ method: String, room: String, params: JSONValue = [:]) async -> Bool {
        guard !busy else { return false }; busy = true; error = nil
        defer { busy = false }
        do {
            var body = params.object; body["room_id"] = .string(room)
            _ = try await call(method, .object(body))
            if method == "groups.disband" {
                data.events.removeValue(forKey: room); data.cursors.removeValue(forKey: room)
                data.drafts.removeValue(forKey: room); data.pending.removeValue(forKey: room); states.removeValue(forKey: room)
            } else { await refresh(room) }
            try await refreshRooms(); return true
        } catch { self.error = error.localizedDescription; return false }
    }
    func save() async {
        guard app.connections.contains(where: { $0.id == connectionID }) else { return }
        do { try await cache.save(data, key: connectionID.uuidString + "-groups") }
        catch { self.error = "The group cache could not be saved." }
    }
}

struct GroupsView: View {
    let app: AppModel
    let connectionID: UUID
    @State private var model: GroupModel?
    @State private var creating = false
    @State private var booting = true
    var body: some View {
        AppList {
            AppIntro("Several looks, one conversation. Hermes orchestrates the agents on your server.")
            if booting && (model?.data.rooms.isEmpty ?? true) { SkeletonRows(count: 3) }
            if let model {
                ForEach(model.data.rooms, id: \.["room_id"].string) { room in
                    NavigationLink { GroupChatView(model: model, room: room) } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "person.2.bubble").foregroundStyle(AppTheme.accent)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(room["name"].string)
                                Text("\(room["members"].array.count) agents").font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 9)
                    }
                }
                if model.data.rooms.isEmpty && !booting {
                    ContentUnavailableView("Cross-Ideas", systemImage: "person.2", description: Text("Invite from two to six agents from this server into a group."))
                }
                if let error = model.error { Text(error).font(.caption).foregroundStyle(AppTheme.accent) }
            }
        }.modernList().navigationTitle("Groups").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                AppToolbarItem(placement: .primaryAction) { Button("New group", systemImage: "plus") { creating = true }.disabled(model?.supported != true) }
            }
            .task { if model == nil { let m = GroupModel(app: app, connectionID: connectionID); model = m; await m.boot() }; booting = false }
            .sheet(isPresented: $creating) { if let model { GroupEditor(model: model) } }
    }
}

private struct GroupEditor: View {
    let model: GroupModel
    @State private var name = ""
    @State private var members = Set<String>()
    @State private var busy = false
    @State private var error: String?
    @State private var roomID = UUID().uuidString
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            AppForm {
                TextField("Name of group", text: $name)
                Section("2 to 6 agents") {
                    ForEach(model.app.profiles) { agent in
                        Toggle(isOn: Binding(get: { members.contains(agent.name) }, set: { enabled in
                            if enabled { members.insert(agent.name) } else { members.remove(agent.name) }
                        })) {
                            HStack { AgentAvatar(name: agent.name, size: 32); Text(agent.title) }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(AppTheme.accent) }
            }.modernList().navigationTitle("New group").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    AppToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    AppToolbarItem(placement: .confirmationAction) {
                        Button("Create") {
                            busy = true
                            Task {
                                do { try await model.create(name: name, members: model.app.profiles.filter { members.contains($0.name) }, id: roomID); dismiss() }
                                catch { self.error = error.localizedDescription }
                                busy = false
                            }
                        }.disabled(busy || name.isEmpty || !(2...6).contains(members.count))
                    }
                }
        }.presentationBackground(AppTheme.background)
    }
}

private struct GroupChatView: View {
    @Bindable var model: GroupModel
    let room: JSONValue
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @State private var renaming = false
    @State private var title = ""
    @State private var disbanding = false
    @State private var retry: JSONValue?
    private var currentRoom: JSONValue { model.states[id]?["room"] ?? room }
    private var id: String { room["room_id"].string }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 25) {
                Text(room["members"].array.map { $0["display_name"].string.isEmpty ? $0["profile"].string : $0["display_name"].string }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                ForEach(model.data.events[id] ?? [], id: \.["event_id"].string) { event in
                    if ["message.user", "message.member"].contains(event["kind"].string) {
                        let member = room["members"].array.first { $0["member_id"] == event["actor"]["id"] }
                        MessageView(message: .init(id: event["event_id"].string, role: event["kind"].string == "message.user" ? "user" : "assistant", text: event["payload"]["text"].string), agent: member?["display_name"].string ?? event["actor"]["id"].string, profileName: member?["profile"].string ?? event["actor"]["id"].string)
                    } else if event["kind"].string == "room.status" {
                        Text(event["payload"]["status"].string).font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array((model.states[id]?["driver_status"]["pending_actions"].array ?? []).enumerated()), id: \.offset) { _, action in
                    VStack(alignment: .leading, spacing: 12) {
                        Text(action["member_id"].string.isEmpty ? "An action awaits your answer" : action["member_id"].string).font(.subheadline.weight(.medium))
                        if action["kind"].string == "approval" {
                            Text(action["approval"]["description"].string.isEmpty ? action["approval"]["command"].string : action["approval"]["description"].string).font(.subheadline).textSelection(.enabled)
                            HStack {
                                Button("Deny") { approve(action, choice: "deny") }.buttonStyle(AppBorderedButtonStyle())
                                Spacer()
                                Button("Allow once") { approve(action, choice: "once") }.buttonStyle(AppProminentButtonStyle())
                            }
                        } else if action["kind"].string == "retry" {
                            Button("Retry this task") { retry = action }
                        } else { Text("This request requires another Hermes interface.").font(.caption).foregroundStyle(.secondary) }
                    }.hermesCard().disabled(model.busy)
                }
                if let error = model.error { Text(error).font(.caption).foregroundStyle(AppTheme.accent) }
            }.padding(.horizontal, 16).padding(.vertical, 20)
        }.defaultScrollAnchor(.bottom).scrollDismissesKeyboard(.interactively).background(AppTheme.background).appNavigationBar()
            .navigationTitle(currentRoom["name"].string).navigationBarTitleDisplayMode(.inline)
            .toolbar { AppToolbarItem(placement: .primaryAction) {
                AppMenu {
                    AppMenuButton("Stop agents", systemImage: "stop.circle") { Task { await model.stop(id) } }
                    AppMenuButton("Rename", systemImage: "pencil") { title = currentRoom["name"].string; renaming = true }
                    AppMenuButton("Dissolve the group", systemImage: "trash", role: .destructive) { disbanding = true }
                } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }.disabled(model.busy)
            } }
            .appAlert("Rename the group", isPresented: $renaming) {
                TextField("Name", text: $title)
                Button("Save") { Task { _ = await model.action("groups.rename", room: id, params: ["name": .string(title), "event_id": .string(UUID().uuidString)]) } }
                Button("Cancel", role: .cancel) { }
            }
            .appConfirm("Dissolve this group permanently?", isPresented: $disbanding) {
                Button("Dissolve", role: .destructive) { Task { if await model.action("groups.disband", room: id, params: ["cancel_id": .string(UUID().uuidString)]) { dismiss() } } }
            } message: { Text("Hermes will stop the agents and close this group for all its members.") }
            .appConfirm("Try this job again?", isPresented: Binding(get: { retry != nil }, set: { if !$0 { retry = nil } })) {
                Button("Try again") { guard let action = retry else { return }; retry = nil; Task { _ = await model.action("groups.retry", room: id, params: ["task_id": action["task_id"]]) } }
            } message: { Text("The result of the previous execution is uncertain. A new attempt can repeat its actions.") }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    TextField("An idea to share…", text: Binding(get: { model.data.drafts[id] ?? "" }, set: { model.data.drafts[id] = $0 }), axis: .vertical).lineLimit(1...5)
                    Button(model.data.pending[id] == nil ? "Send" : "Try again") {
                        Task { await model.send(id, text: model.data.drafts[id] ?? "") }
                    }.disabled(model.busy || ((model.data.drafts[id] ?? "").isEmpty && model.data.pending[id] == nil))
                }.padding(.horizontal, 16).padding(.vertical, 8)
                    .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 22))
                    .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(AppTheme.line))
                    .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 8).background(AppTheme.background)
            }
            .task(id: phase) {
                guard phase == .active else { await model.save(); return }
                // Native hosted rooms expose cursor-based logs, not per-token WS notifications.
                // Pull deltas only while this room is visible; cached rows never disappear.
                while !Task.isCancelled {
                    await model.refresh(id)
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
            .onDisappear { Task { await model.save() } }
    }
    private func approve(_ action: JSONValue, choice: String) {
        let requestID = action["approval"]["request_id"].isNull ? action["request_id"] : action["approval"]["request_id"]
        Task { _ = await model.action("groups.approve", room: id, params: ["member_id": action["member_id"], "task_id": action["task_id"], "execution_generation": action["execution_generation"], "request_id": requestID, "choice": .string(choice)]) }
    }

}
