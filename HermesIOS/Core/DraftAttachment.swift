import Foundation

struct DraftAttachment: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var mimeType: String
    var size: Int
    var remotePath: String?
    var remoteReference: String?
    /// The image type Hermes read from the uploaded bytes. Set only on a shared gateway, where the message itself names its images.
    var remoteMime: String?
    var runtimeID: String?
    var isImage: Bool { mimeType.hasPrefix("image/") && ["png", "jpg", "jpeg", "webp", "gif"].contains((name as NSString).pathExtension.lowercased()) }
    static let maximumBytes = 10 * 1024 * 1024
    static let maximumCount = 4
}

extension [DraftAttachment] {
    /// The images as `prompt.submit` names them. Every attempt of a message sends the same list.
    var submitted: [JSONValue] {
        compactMap { item in
            guard let path = item.remotePath, let mime = item.remoteMime else { return nil }
            return ["path": .string(path), "mime": .string(mime)]
        }
    }
}
