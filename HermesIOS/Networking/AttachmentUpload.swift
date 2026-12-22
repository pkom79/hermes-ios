import Foundation

extension HermesSocket {
    /// Puts one file next to a chat and returns it with what the message must say about it.
    /// A shared gateway takes images by content and wants them named in `prompt.submit`. Everything else becomes a reference in the text.
    func upload(_ item: DraftAttachment, dataURL: String, to session: String, profile: String) async throws -> DraftAttachment {
        var item = item
        if item.isImage, sessionAuthority {
            let result: JSONValue
            imagesUploaded.insert(session)
            do {
                result = try await call("image.attach_bytes", ["session_id": .string(session), "content_base64": .string(dataURL), "filename": .string(item.name)],
                                        sessionProfile: profile, timeout: 90)
            } catch let refusal as RPCFailure where refusal.reason == "invalid_params" || refusal.message == "invalid_params" {
                throw RPCFailure("Hermes can’t read \(item.name). Try a JPEG or PNG.", code: refusal.code, reason: refusal.reason)
            }
            guard result["attached"].bool, !result["path"].string.isEmpty, !result["mime"].string.isEmpty else { throw RPCFailure("Hermes didn’t accept \(item.name).") }
            item.remotePath = result["path"].string; item.remoteMime = result["mime"].string; item.remoteReference = nil
        } else {
            let result = try await call("file.attach", ["session_id": .string(session), "name": .string(item.name), "data_url": .string(dataURL)],
                                        sessionProfile: profile, timeout: 90)
            guard result["attached"].bool, !result["path"].string.isEmpty else { throw RPCFailure("Hermes didn’t accept \(item.name).") }
            item.remotePath = result["path"].string; item.remoteReference = result["ref_text"].string; item.remoteMime = nil
            guard item.isImage || item.remoteReference?.isEmpty == false else { throw RPCFailure("Hermes didn’t confirm \(item.name).") }
        }
        item.runtimeID = session
        return item
    }

    /// Gateways that aren't shared keep images with the chat until its next message.
    func attachImage(_ path: String, to session: String, profile: String) async throws {
        // Hermes accepts file URLs. Percent encoding also preserves spaces and quotes.
        _ = try await call("image.attach", ["session_id": .string(session), "path": .string(URL(fileURLWithPath: path).absoluteString)], sessionProfile: profile)
    }
}
