import Foundation
import Observation

@MainActor @Observable
final class NativeToolSession {
    let app: AppModel
    let profile: String
    let connectionID: UUID?
    var data: JSONValue = .null
    var loading = false
    var error: String?
    var busy = false
    @ObservationIgnored private var resourceKey: String?
    @ObservationIgnored private var loadID = UUID()

    /// Without `profile`, the session follows the current chat's profile and fails once it changes.
    /// With an explicit `profile`, it stays pinned to that agent whatever the chat shows (settings, agent hub).
    private let pinned: Bool
    init(_ app: AppModel, profile explicit: String? = nil) {
        self.app = app; profile = explicit ?? app.profile; pinned = explicit != nil; connectionID = app.activeConnection?.id
    }

    func request(_ path: String, method: String = "GET", body: JSONValue? = nil,
                 query: [URLQueryItem] = [], rpc: Bool = false) async throws -> JSONValue {
        guard !app.demo else { throw RPCFailure("Connect your Hermes to perform this action.") }
        return try await app.toolRequest(path, method: method, body: body, query: query,
            connectionID: connectionID, profile: profile, rpc: rpc, pinned: pinned)
    }

    func load(_ path: String, query: [URLQueryItem] = [], rpc: Bool = false) async {
        let key = "\(connectionID?.uuidString ?? "demo")|\(profile)|\(path)|\(query)"
        guard !loading || resourceKey != key else { return }
        if resourceKey != key { data = app.toolCache[key] ?? .null; resourceKey = key }
        let attempt = UUID(); loadID = attempt
        loading = true; error = nil
        defer { if loadID == attempt { loading = false } }
        do {
            #if DEBUG
            // Lets UI tests and screenshots see the first-load placeholders of the demo.
            if app.demo, ProcessInfo.processInfo.arguments.contains("--demo-slow") { try await Task.sleep(for: .seconds(4)) }
            #endif
            let result = app.demo ? Self.preview(path) : try await request(path, query: query, rpc: rpc)
            try Task.checkCancellation()
            guard loadID == attempt else { return }
            // A poll that brings nothing new must not redraw the screen.
            if data != result { data = result }
            app.toolCache[key] = result
        } catch is CancellationError { }
        catch {
            guard loadID == attempt else { return }
            if let failure = error as? RPCFailure, [404, 405, -32601].contains(failure.code) {
                self.error = "This tool is not available on this Hermes server. Check its version and, for Kanban, activation of the plugin."
            } else { self.error = error.localizedDescription }
        }
    }

    func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do { try await action() }
        catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }

    private static func preview(_ path: String) -> JSONValue {
        switch path {
        case "/api/skills": [
            ["name": "web-research", "description": "Explore, cross-reference and cite reliable sources.", "enabled": true, "provenance": "bundled"],
            ["name": "daily-briefing", "description": "A clear point about what matters today.", "enabled": true, "provenance": "agent"],
            ["name": "writing", "description": "Find the right tone and refine your texts.", "enabled": false, "provenance": "bundled"]]
        case "/api/model/options": ["model": "Hermes", "provider": "nous", "providers": [["slug": "nous", "name": "Nous Research", "models": ["Hermes"], "is_current": true]]]
        case "projects.list": ["projects": [["id": "demo-project", "name": "My workspace", "description": "Your agent's projects and files.", "primary_path": "~/Projects", "folders": [["path": "~/Projects", "label": "Projects"]]]]]
        case "/api/plugins/kanban/boards": ["current": "default", "boards": [["slug": "default", "name": "My projects", "total": 3]]]
        case "/api/plugins/kanban/board": ["columns": [
            ["name": "todo", "tasks": [["id": "demo-1", "title": "Preparing the next idea", "body": "Put down the first tracks and choose a direction.", "status": "todo"]]],
            ["name": "running", "tasks": [["id": "demo-2", "title": "Exploring Opportunities", "assignee": "Atlas", "status": "running"]]],
            ["name": "done", "tasks": [["id": "demo-3", "title": "Plan my day", "status": "done"]]]]]
        default: [:]
        }
    }
}
