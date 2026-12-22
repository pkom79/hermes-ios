import Foundation
import Observation
import UIKit
@preconcurrency import UserNotifications

@MainActor @Observable
final class PushNotifications {
    static let shared = PushNotifications()
    private static let path = "/api/plugins/hermes-ios-push"
    var pendingTarget: NotificationTarget?
    var statuses: [UUID: String] = [:]
    var busy = Set<UUID>()
    var authorized = false
    var enabled: Set<UUID>
    /// Show the chat's name and the first words of a reply in alerts. Off until someone turns it on.
    private(set) var previews: Bool
    /// Tell this iPhone when a routine reports.
    private(set) var routines: Bool
    /// Servers without an up-to-date extension are asked once per launch, not at every message.
    private var withoutExpected = Set<UUID>()
    private var deviceToken: String?
    private var connections: [SavedConnection] = []
    private var syncing = false
    private var resync = false
    private let defaults = UserDefaults.standard
    let installationID: String
    /// Set by AppModel: whether a banner for this notification must stay silent (chat on screen, voice call).
    var suppressesPresentation: (@MainActor (NotificationEnvelope) -> Bool)?

    private init() {
        enabled = Set((UserDefaults.standard.stringArray(forKey: "push.enabled") ?? []).compactMap(UUID.init(uuidString:)))
        previews = UserDefaults.standard.bool(forKey: "push.previews")
        routines = UserDefaults.standard.object(forKey: "push.routines") as? Bool ?? true
        installationID = UserDefaults.standard.string(forKey: "push.installation") ?? UUID().uuidString
        UserDefaults.standard.set(installationID, forKey: "push.installation")
        if let data = UserDefaults.standard.data(forKey: "push.target") {
            pendingTarget = try? JSONDecoder().decode(NotificationTarget.self, from: data)
        }
    }

    func configure(_ saved: [SavedConnection]) async {
        connections = saved
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorized = [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
        if !authorized {
            for id in enabled { statuses[id] = "Allow notifications in iPhone settings." }
        }
        if authorized && !enabled.isEmpty { UIApplication.shared.registerForRemoteNotifications() }
        // Registering rotates the encryption key and costs one request per connection: only when something changed,
        // or after a long while (so a server that lost the registration gets it back).
        let signature = "\(deviceToken ?? "")|\(authorized)|\(enabled.map(\.uuidString).sorted())|\(saved.map { $0.id.uuidString }.sorted())|\(previews)|\(routines)"
        if signature == lastSyncSignature, Date.now.timeIntervalSince(lastSyncAt) < 6 * 3600 { return }
        if deviceToken != nil { await synchronize(); lastSyncSignature = signature; lastSyncAt = .now }
    }
    private var lastSyncSignature = ""
    private var lastSyncAt = Date.distantPast

    #if DEBUG
    func authorizeFixtureIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--notification-fixture-permission"),
              connections.first?.endpoint.baseURL.host == "127.0.0.1" else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }
    #endif

    func receiveToken(_ data: Data) {
        deviceToken = data.map { String(format: "%02x", $0) }.joined()
        Task { await synchronize() }
    }

    func registrationFailed() {
        for id in enabled { statuses[id] = "The Apple registration failed. Try again." }
    }

    func open(_ target: NotificationTarget) {
        pendingTarget = target
        defaults.set(try? JSONEncoder().encode(target), forKey: "push.target")
    }

    func opened(_ target: NotificationTarget) {
        guard pendingTarget == target else { return }
        pendingTarget = nil; defaults.removeObject(forKey: "push.target")
    }

    func setEnabled(_ value: Bool, for connection: SavedConnection) async {
        guard !busy.contains(connection.id) else { return }
        busy.insert(connection.id)
        defer { busy.remove(connection.id) }
        let http = HermesHTTP(connection)
        defer { http.invalidate() }
        do {
            if value {
                let status = try await http.request(Self.path + "/status")
                guard status["ready"].bool else { throw RPCFailure(Self.problem(status)) }
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                authorized = granted
                guard granted else { throw RPCFailure("Allow notifications in iPhone settings.") }
                enabled.insert(connection.id); save()
                statuses[connection.id] = "Connecting to Apple notifications…"
                UIApplication.shared.registerForRemoteNotifications()
                if deviceToken != nil { await synchronize() }
            } else {
                // Revoke on the server first: a local switch alone cannot stop APNs.
                _ = try await http.request(Self.path + "/devices/" + installationID + "/" + connection.id.uuidString, method: "DELETE")
                enabled.remove(connection.id); save(); statuses[connection.id] = "Off"
                NotificationKeyStore.remove(for: connection.id)
                await synchronize() // A registration already in flight must observe the new preference.
            }
        } catch {
            statuses[connection.id] = (error as? RPCFailure)?.code == 404
                ? "This server doesn’t have the Hermes PK Push extension."
                : error.localizedDescription
        }
    }

    private static func problem(_ status: JSONValue) -> String {
        switch status["problem"].string {
        case "key_refused": "Apple refused this server’s push key."
        case "sender_stopped": "This server can’t send alerts right now. Try again in a minute."
        default: "Alerts aren’t set up on this server yet."
        }
    }

    func setPreferences(previews: Bool? = nil, routines: Bool? = nil) async {
        if let previews { self.previews = previews; defaults.set(previews, forKey: "push.previews") }
        if let routines { self.routines = routines; defaults.set(routines, forKey: "push.routines") }
        await synchronize()
    }

    /// Sends one alert through the server and Apple back to this iPhone.
    func sendTest(to connection: SavedConnection) async {
        guard !busy.contains(connection.id) else { return }
        busy.insert(connection.id)
        defer { busy.remove(connection.id) }
        let http = HermesHTTP(connection)
        defer { http.invalidate() }
        do {
            let status = try await http.request(Self.path + "/status")
            guard status["ready"].bool else { throw RPCFailure(Self.problem(status)) }
            _ = try await http.request(Self.path + "/test", method: "POST", body: ids(connection.id))
            statuses[connection.id] = "Test sent. It should arrive within a few seconds."
        } catch {
            statuses[connection.id] = (error as? RPCFailure)?.code == 404
                ? "This server doesn’t know this iPhone yet. Turn alerts off and on again."
                : "Couldn’t send a test. " + error.localizedDescription
        }
    }

    private func ids(_ connection: UUID) -> JSONValue {
        ["installation_id": .string(installationID), "connection_id": .string(connection.uuidString)]
    }

    // MARK: Replies this iPhone waits for

    /// Asks the server to say how the reply to this message ends. Never delays or blocks the message itself.
    /// `steering`: the message went into the run already going, so that run's end is the news.
    func expect(_ submission: String?, text: String, in chat: ChatSnapshot, over http: HermesHTTP?, steering: Bool = false) {
        guard let http, let submission, !chat.storedID.isEmpty else { return }
        let connection = http.connection.id
        guard enabled.contains(connection), !withoutExpected.contains(connection) else { return }
        guard case .object(var body) = ids(connection) else { return }
        body["profile"] = .string(chat.profile); body["session_id"] = .string(chat.storedID)
        body["submission_id"] = .string(submission); body["digest"] = .string(NotificationEnvelope.digest(text)); body["current"] = .bool(steering)
        Task {
            do { _ = try await http.request(Self.path + "/expected", method: "PUT", body: .object(body)) }
            catch let failure as RPCFailure where [404, 405].contains(failure.code) { withoutExpected.insert(connection) }
            catch {}
        }
    }

    /// The message never reached Hermes, or was handed to a run that already has its own alert.
    func stopExpecting(_ submission: String?, over http: HermesHTTP?) {
        guard let http, let submission, enabled.contains(http.connection.id), !withoutExpected.contains(http.connection.id) else { return }
        Task { _ = try? await http.request(Self.path + "/expected/" + installationID + "/" + submission, method: "DELETE") }
    }

    /// Removes the delivered banners of one conversation thread (the same hash the server sends as `thread-id`).
    func clearDelivered(connection: UUID, profile: String, session: String) {
        let thread = NotificationEnvelope.threadID(connection: connection, profile: profile, session: session)
        Task {
            let center = UNUserNotificationCenter.current()
            let ids = await center.deliveredNotifications().filter { $0.request.content.threadIdentifier == thread }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    /// The question behind these alerts was answered somewhere else.
    func removeDelivered(prompt: String) async {
        let center = UNUserNotificationCenter.current()
        let ids = await center.deliveredNotifications().filter { delivered in
            (delivered.request.content.userInfo["hermes"] as? [String: Any])?["prompt_id"] as? String == prompt
        }.map(\.request.identifier)
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }

    private func save() { defaults.set(enabled.map(\.uuidString), forKey: "push.enabled") }

    private func synchronize() async {
        guard !syncing else { resync = true; return }
        syncing = true
        defer { syncing = false }
        repeat {
            resync = false
            guard let deviceToken else { return }
            for connection in connections {
                let http = HermesHTTP(connection)
                defer { http.invalidate() }
                do {
                    if enabled.contains(connection.id) && authorized {
                        #if targetEnvironment(simulator)
                        let environment = "sandbox"
                        #else
                        // Development signing still uses the APNs sandbox in Release builds.
                        let environment = Self.apnsEnvironment
                        #endif
                        var body: [String: JSONValue] = [
                            "installation_id": .string(installationID), "connection_id": .string(connection.id.uuidString),
                            "token": .string(deviceToken), "environment": .string(environment),
                            "previews": .bool(previews), "routines": .bool(routines)
                        ]
                        // A fresh key at every registration; sent only over a channel that protects it.
                        let secure = NotificationKeyTransport.allowsKey(over: connection.endpoint.baseURL)
                        let key = secure ? NotificationKeyStore.generateKey() : nil
                        if let key { body["key"] = .string(key.base64EncodedString()) }
                        let result = try await http.request(Self.path + "/devices", method: "PUT", body: .object(body))
                        guard result["registered"].bool else { throw RPCFailure("The server did not confirm registration for notifications.") }
                        // The server now holds the new key: keep the same one on this side. If the keychain
                        // refuses it, the next registration rotates again and pushes stay generic until then.
                        let stored = key.map { NotificationKeyStore.store($0, for: connection.id) } ?? false
                        if !stored { NotificationKeyStore.remove(for: connection.id) }
                        if enabled.contains(connection.id) {
                            statuses[connection.id] = !secure
                                ? "On, without previews. This server’s address isn’t HTTPS or Tailscale."
                                : stored ? "On" : "On, without previews."
                        } else { resync = true }
                    } else {
                        _ = try await http.request(Self.path + "/devices/" + installationID + "/" + connection.id.uuidString, method: "DELETE")
                        NotificationKeyStore.remove(for: connection.id)
                    }
                } catch {
                    if enabled.contains(connection.id) { statuses[connection.id] = "Couldn’t turn on alerts. " + error.localizedDescription }
                }
            }
        } while resync
    }

    static var apnsEnvironment: String {
        // Read our signed provisioning profile, not the Debug/Release configuration:
        // a Release app installed from Xcode still uses the development APNs service.
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url),
           let start = data.range(of: Data("<?xml".utf8)), let end = data.range(of: Data("</plist>".utf8)),
           let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
           let entitlements = plist["Entitlements"] as? [String: Any],
           let environment = entitlements["aps-environment"] as? String {
            return environment == "production" ? "production" : "sandbox"
        }
        return "production" // App Store apps have no embedded development profile.
    }
}

/// UIKit's completion handler, called once from the main actor.
private struct Completion: @unchecked Sendable { let run: () -> Void }

final class NotificationAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        ApprovalResponder.registerCategory()
        return true
    }

    /// Silent pushes: the hourly refresh of the widgets' figures, and a question answered somewhere else.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        let hermes = userInfo["hermes"] as? [String: Any]
        switch hermes?["kind"] as? String {
        case "widgets": return await WidgetRefresh.runInBackground() ? .newData : .failed
        case "clear":
            guard let prompt = hermes?["prompt_id"] as? String else { return .noData }
            await PushNotifications.shared.removeDelivered(prompt: prompt)
            return .newData
        default: return .noData
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushNotifications.shared.receiveToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushNotifications.shared.registrationFailed()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        guard let data = try? JSONSerialization.data(withJSONObject: content.userInfo), let json = try? JSONValue.decode(data) else { return completionHandler() }
        if let answer = NotificationApproval.Answer(rawValue: response.actionIdentifier) {
            guard let approval = NotificationApproval(json) else { return completionHandler() }
            let finish = Completion(run: completionHandler)
            Task { @MainActor in
                let lease = BackgroundLease(name: "Answer an approval")
                await ApprovalResponder.report(await ApprovalResponder.answer(answer, to: approval), for: content)
                finish.run()
                lease.end()
            }
            return
        }
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier, let target = NotificationTarget(json) {
            Task { @MainActor in PushNotifications.shared.open(target) }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let envelope = (try? JSONSerialization.data(withJSONObject: notification.request.content.userInfo))
            .flatMap { try? JSONValue.decode($0) }.flatMap { NotificationEnvelope($0) }
        // An agent's deliberate ios_notify (kind tool) and a test always show. Automatic alerts are
        // silenced when the conversation is on screen or a voice call is running.
        let silent = await MainActor.run {
            envelope.map { ![.tool, .test].contains($0.kind) && (PushNotifications.shared.suppressesPresentation?($0) ?? false) } ?? false
        }
        return silent ? [] : [.banner, .sound, .list]
    }
}
