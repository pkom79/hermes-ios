import Foundation

struct SavedConnection: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var endpoint: Endpoint
    var mode: String = "basic"
    /// Fills in the form when a session ends. The password is never kept.
    var username: String?
}

/// Do not forward login bodies or cookies to a redirect target.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class HermesHTTP {
    let connection: SavedConnection
    let session: URLSession
    let socketSession: URLSession
    private let redirects = NoRedirects()
    private var token: String?
    private var savedCookies: Data?

    init(_ connection: SavedConnection) {
        self.connection = connection
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 180
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: c, delegate: redirects, delegateQueue: nil)
        let ws = URLSessionConfiguration.ephemeral
        ws.timeoutIntervalForRequest = 15
        ws.timeoutIntervalForResource = 7 * 24 * 60 * 60
        ws.urlCache = nil
        socketSession = URLSession(configuration: ws, delegate: redirects, delegateQueue: nil)
        if connection.mode == "token", let data = Keychain.read(connection.id.uuidString) { token = String(data: data, encoding: .utf8) }
        else if let data = Keychain.read(connection.id.uuidString), let cookies = try? JSONDecoder().decode([StoredCookie].self, from: data) {
            cookies.compactMap(\.cookie).forEach { session.configuration.httpCookieStorage?.setCookie($0) }
        }
    }

    func request(_ path: String, method: String = "GET", body: JSONValue? = nil, query: [URLQueryItem] = []) async throws -> JSONValue {
        var request = URLRequest(url: connection.endpoint.url(path, query: query))
        request.httpMethod = method
        request.timeoutInterval = path == "/api/audio/tts-lease" ? 10 : path.hasPrefix("/api/audio/") ? 180 : 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue(token, forHTTPHeaderField: "X-Hermes-Session-Token") }
        if let body {
            request.httpBody = try await Task.detached(priority: .userInitiated) { try body.data() }.value
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw RPCFailure("Hermes sent a reply this app can’t read.") }
        if response.statusCode == 401 {
            throw RPCFailure(path == "/auth/password-login" ? "Incorrect username or password." : "Your session ended. Sign in again.", code: 401)
        }
        guard (200...299).contains(response.statusCode) else {
            let failure = try? JSONValue.decode(data)
            let detail = failure?["detail"].string ?? ""
            // A refusal is not an expired session: signing in again would not help.
            let fallback = response.statusCode == 403 ? "Hermes refused this request." : "Hermes returned HTTP \(response.statusCode)."
            let message = detail.isEmpty ? fallback : String(detail.prefix(600))
            throw RPCFailure(response.statusCode == 429 ? "Too many attempts, try again in a moment." : message, code: response.statusCode)
        }
        try persistCookies()
        guard !data.isEmpty else { return .object([:]) }
        let decoded = try await Task.detached(priority: .userInitiated) { try JSONValue.decode(data) }.value
        try Task.checkCancellation()
        return decoded
    }

    func signIn(username: String, password: String) async throws {
        _ = try await request("/auth/password-login", method: "POST", body: ["provider": "basic", "username": .string(username), "password": .string(password)])
    }

    func useToken(_ value: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RPCFailure("Enter your Hermes session token.") }
        token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        try Keychain.save(Data(token!.utf8), key: connection.id.uuidString)
    }

    func socketRequest(path: String = "/api/ws", query: [URLQueryItem] = []) async throws -> URLRequest {
        let url: URL
        do {
            // A single-use ticket keeps long-lived credentials out of WebSocket URLs (and proxy logs).
            let response = try await request("/api/auth/ws-ticket", method: "POST", body: [:])
            guard !response["ticket"].string.isEmpty else { throw RPCFailure("Hermes didn’t let this app open a live connection. Try again.") }
            url = connection.endpoint.socket(ticket: response["ticket"].string, path: path, query: query)
        } catch let failure as RPCFailure where token != nil && [401, 404, 405].contains(failure.code) {
            // Loopback/insecure gateways have no ticket route: only they still take `?token=`.
            url = connection.endpoint.socket(token: token, path: path, query: query)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        return request
    }

    private func persistCookies() throws {
        guard connection.mode != "token" else { return }
        let cookies = (session.configuration.httpCookieStorage?.cookies ?? []).map(StoredCookie.init)
        guard !cookies.isEmpty else { return }
        // Keychain writes are synchronous: only write when the session cookies actually changed.
        let data = try JSONEncoder().encode(cookies)
        guard data != savedCookies else { return }
        try Keychain.save(data, key: connection.id.uuidString)
        savedCookies = data
    }

    func invalidate() { session.invalidateAndCancel(); socketSession.invalidateAndCancel() }
}
