import Foundation

/// Why Hermes is not connected, in words that say what to do.
enum ConnectionProblem: Equatable, Sendable {
    case noInternet, unreachable, restarting, refused, signIn

    static func classify(_ error: any Error, online: Bool = true) -> Self {
        if let failure = error as? RPCFailure {
            switch failure.code {
            case 401: return .signIn
            case 403: return .refused
            case 502, 503, 504: return .restarting
            default: return online ? .unreachable : .noInternet
            }
        }
        if let failure = error as? URLError {
            switch failure.code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return .noInternet
            // The computer answered, but nothing listens on the port: Hermes itself is stopped or starting.
            case .cannotConnectToHost where online: return .restarting
            default: break
            }
        }
        return online ? .unreachable : .noInternet
    }

    var title: String {
        switch self {
        case .noInternet: "No internet connection"
        case .unreachable: "Can’t reach Hermes"
        case .restarting: "Hermes is restarting"
        case .refused: "Hermes refused the connection"
        case .signIn: "Sign in again"
        }
    }

    func advice(host: String) -> String {
        switch self {
        case .noInternet: "Hermes PK reconnects when your iPhone is back online."
        case .unreachable: Self.usesTailscale(host) ? "Check that Tailscale is on, on this iPhone and on the Hermes computer." : "Check that the Hermes computer is on and online."
        case .restarting: "The Hermes computer answers, but Hermes isn’t ready yet. Trying again."
        case .refused: "The server doesn’t accept this address or iPhone. Your sign-in is unchanged. Trying again."
        case .signIn: "Your session ended. Your chats and drafts are still here."
        }
    }

    /// Tailscale names, and its 100.64.0.0/10 address range.
    static func usesTailscale(_ host: String) -> Bool {
        if host.hasSuffix(".ts.net") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    /// A refusal rarely clears within seconds, so its pauses grow longer.
    func pause(attempt: Int) -> Double {
        self == .refused ? min(5 * pow(2, Double(attempt - 1)), 60) : min(pow(2, Double(attempt - 1)), 20)
    }
}

/// What the interface says about the connection. Short interruptions are not worth a word.
enum ConnectionStatus: Equatable, Sendable {
    case connected, checking, connecting, problem(ConnectionProblem)
}
