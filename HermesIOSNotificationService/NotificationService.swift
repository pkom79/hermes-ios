@preconcurrency import UserNotifications

/// Decrypts the end-to-end encrypted content and writes the alert. No networking, no UI, no logging:
/// on any failure the generic fallback content is delivered unchanged.
final class NotificationService: UNNotificationServiceExtension {
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var fallback: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler
        fallback = request.content
        contentHandler(Self.decrypted(request.content))
        self.contentHandler = nil
    }

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let fallback { contentHandler(fallback) }
        contentHandler = nil
    }

    private static func decrypted(_ original: UNNotificationContent) -> UNNotificationContent {
        guard let data = try? JSONSerialization.data(withJSONObject: original.userInfo),
              let payload = try? JSONValue.decode(data), let envelope = NotificationEnvelope(payload),
              let enc = envelope.enc, let key = NotificationKeyStore.key(for: envelope.connectionID),
              let clear = NotificationCrypto.decrypt(enc, key: key, eventID: envelope.eventID),
              let text = NotificationText(envelope, clear),
              let content = original.mutableCopy() as? UNMutableNotificationContent else { return original }
        content.title = text.title; content.subtitle = text.subtitle; content.body = text.body
        // Approve and Deny exist only on an alert that shows the exact command.
        if let command = text.command, let prompt = envelope.promptID {
            content.categoryIdentifier = NotificationApproval.category
            content.userInfo[NotificationApproval.payloadKey] = ["prompt_id": prompt, "command": command]
        }
        return content
    }
}
