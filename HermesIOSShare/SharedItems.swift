import Foundation
import UniformTypeIdentifiers

/// What another app shared: text and links go into the message, photos and files are sent with it.
struct SharedItems: Sendable {
    var text = ""
    var files: [AgentHandoff.File] = []
    /// Why something was left out.
    var problem: String?

    @MainActor
    static func load(_ items: [NSExtensionItem], into folder: URL) async -> SharedItems {
        var shared = SharedItems()
        var texts: [String] = []
        for provider in items.flatMap({ $0.attachments ?? [] }) {
            do {
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    try shared.add(try await file(from: provider, as: .image, in: folder))
                } else if let type = provider.registeredTypeIdentifiers.compactMap({ UTType($0) }).first(where: { !$0.conforms(to: .url) && !$0.conforms(to: .text) && $0.conforms(to: .data) }) {
                    try shared.add(try await file(from: provider, as: type, in: folder))
                } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    try shared.add(try await file(from: provider, as: .data, in: folder))
                } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    if let url = try await url(from: provider) { texts.append(url.absoluteString) }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.text.identifier) {
                    if let text = try await text(from: provider) { texts.append(text) }
                } else { shared.problem = "This kind of item can’t be sent to an agent." }
            } catch let failure as RPCFailure { shared.problem = failure.message }
            catch { shared.problem = "One item couldn’t be opened." }
        }
        // Safari shares the page's title next to its link.
        if let title = items.first?.attributedContentText?.string, !title.isEmpty, !texts.contains(where: { $0.contains(title) }) { texts.insert(title, at: 0) }
        shared.text = texts.joined(separator: "\n")
        return shared
    }

    private mutating func add(_ file: AgentHandoff.File) throws {
        guard files.count < DraftAttachment.maximumCount else { throw RPCFailure("Only the first \(DraftAttachment.maximumCount) files will be sent.") }
        guard file.size > 0, file.size <= DraftAttachment.maximumBytes else { throw RPCFailure("\(file.name) is larger than 10 MB, so it won’t be sent.") }
        files.append(file)
    }

    /// Copies the item: the original disappears as soon as the callback returns. Photos become JPEG, as in the app.
    @MainActor private static func file(from provider: NSItemProvider, as type: UTType, in folder: URL) async throws -> AgentHandoff.File {
        let suggested = provider.suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                do {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    var name = suggested.map { ($0 as NSString).pathExtension.isEmpty ? $0 + "." + url.pathExtension : $0 } ?? url.lastPathComponent
                    let own = folder.appendingPathComponent(UUID().uuidString)
                    let kind = UTType(filenameExtension: url.pathExtension) ?? type
                    var mime = kind.preferredMIMEType ?? "application/octet-stream"
                    if kind.conforms(to: .image), ![.png, .gif, .webP].contains(kind) {
                        try PhotoAttachment.jpeg(try Data(contentsOf: url, options: .mappedIfSafe)).write(to: own)
                        name = (name as NSString).deletingPathExtension + ".jpg"; mime = "image/jpeg"
                    } else { try FileManager.default.copyItem(at: url, to: own) }
                    let size = try own.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    continuation.resume(returning: AgentHandoff.File(name: name, mimeType: mime, url: own, size: size))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    @MainActor private static func url(from provider: NSItemProvider) async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: url) }
            }
        }
    }

    @MainActor private static func text(from provider: NSItemProvider) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: String.self) { text, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: text) }
            }
        }
    }
}
