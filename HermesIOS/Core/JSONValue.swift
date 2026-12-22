import Foundation

public enum JSONValue: Codable, Sendable, Equatable {
    case object([String: JSONValue]), array([JSONValue]), string(String), number(Double), bool(Bool), null

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    public subscript(_ key: String) -> JSONValue { object[key] ?? .null }
    public var object: [String: JSONValue] { if case .object(let v) = self { v } else { [:] } }
    public var array: [JSONValue] { if case .array(let v) = self { v } else { [] } }
    public var string: String { if case .string(let v) = self { v } else { "" } }
    public var bool: Bool { if case .bool(let v) = self { v } else { false } }
    public var double: Double { if case .number(let v) = self { v } else { 0 } }
    public var int: Int { Int(double) }
    public var isNull: Bool { self == .null }
    /// Wire/HTTP decoding goes through JSONSerialization: one pass, no throwing type probes per value.
    public static func decode(_ data: Data) throws -> JSONValue {
        JSONValue(foundation: try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    init(foundation value: Any) {
        switch value {
        case let number as NSNumber:
            self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
        case let text as String: self = .string(text)
        case let object as [String: Any]: self = .object(object.mapValues(JSONValue.init(foundation:)))
        case let array as [Any]: self = .array(array.map(JSONValue.init(foundation:)))
        default: self = .null
        }
    }
    public func data() throws -> Data { try JSONEncoder().encode(self) }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral, ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(uniqueKeysWithValues: elements)) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

public struct RPCFailure: Error, LocalizedError, Sendable {
    public let code: Int
    public let message: String
    public let reason: String?
    public init(_ message: String, code: Int = 0, reason: String? = nil) { self.message = message; self.code = code; self.reason = reason }
    public init(responseError: JSONValue) {
        self.init(responseError["message"].string, code: responseError["code"].int,
                  reason: responseError["data"]["reason"].isNull ? nil : responseError["data"]["reason"].string)
    }
    public var sessionOwnedElsewhere: Bool {
        if let reason { return reason == "SESSION_NOT_OWNED" }
        return code == 4090 && message.contains("already has a live owner")
    }
    /// Only documented refusals before admission prove that a prompt was not sent.
    /// Internal/server and transport errors can arrive after the turn has started.
    public var rejectsPromptBeforeAdmission: Bool {
        (4000...4999).contains(code) || [401, 403, 5070, 5071, 5072, -32601, -32602].contains(code)
    }
    /// The saved submission ID is already known with other text: the first copy did arrive.
    public var alreadyAdmitted: Bool { reason == "admission_conflict" || message == "admission_conflict" }
    /// Hermes no longer knows this option (an older or newer server): ask again without it.
    public var rejectsParameters: Bool { reason == "invalid_params" || [4000, -32602].contains(code) }
    public var retryableSessionResume: Bool { code == 4007 || code == 4009 }
    public static let ownershipMessage = "This thread is still open in another Hermes interface. Your message has not been sent and your draft is kept. Close this thread in the interface that holds it, then try again here. You can also continue in a new thread with this draft."
    public var errorDescription: String? { message }
}

public enum Wire {
    /// Hermes coalesces several newline-delimited envelopes into one WebSocket message.
    /// A malformed envelope is skipped, never fatal: one bad frame must not drop the connection
    /// (and a replayed bad frame would otherwise loop reconnects forever).
    public static func frames(_ text: String) -> [JSONValue] {
        text.split(separator: "\n").compactMap { line in
            line.trimmingCharacters(in: .whitespaces).isEmpty ? nil : try? JSONValue.decode(Data(line.utf8))
        }
    }

    public static func frames(_ data: Data) -> [JSONValue] { frames(String(decoding: data, as: UTF8.self)) }
}

/// The shared gateway advertises session_authority in gateway.ready. Standalone
/// servers use the original session contract and reject some newer fields.
enum SessionWire {
    static func parameters(_ method: String, _ params: JSONValue, authority: Bool, requestID: String, sessionProfile: String? = nil) -> JSONValue {
        guard authority else { return params }
        guard case .object(var body) = params else { return params }
        // The shared gateway resolves a runtime ID within its owning profile.
        // Standalone handlers reject this extra field on session-bound calls.
        if let sessionProfile, !sessionProfile.isEmpty, body["profile"] == nil, body["session_id"] != nil {
            body["profile"] = .string(sessionProfile)
        }
        switch method {
        case "session.create", "session.resume":
            body.removeValue(forKey: "close_on_disconnect")
            if method == "session.create", body["source"] == nil { body["source"] = "gui" }
            if method == "session.resume" { body["display_projection"] = true }
        case "prompt.submit":
            if body["submission_id"] == nil && body["input_id"] == nil {
                body["submission_id"] = .string(requestID)
            }
        default: break
        }
        return .object(body)
    }
}
