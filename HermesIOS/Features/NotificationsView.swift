import SwiftUI

struct NotificationsView: View {
    let connections: [SavedConnection]
    @State private var push = PushNotifications.shared
    var body: some View {
        AppList {
            Section {
                Label("Find the right thread", systemImage: "bell.badge")
                    .font(.headline).padding(.vertical, 6)
                Text("Get answers and messages from your routines, even when the app is closed. Tap a notification to open your conversation.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section {
                ForEach(connections) { connection in
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(connection.name, isOn: Binding(get: { push.enabled.contains(connection.id) }, set: { value in
                            Task { await push.setEnabled(value, for: connection) }
                        })).disabled(push.busy.contains(connection.id))
                        if let status = push.statuses[connection.id] {
                            Text(status).font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 4)
                }
            } header: { Text("Your servers") } footer: {
                Text("The preview is encrypted from end to end: Apple only sees a generic review, and only this iPhone deciphers it. It requires an HTTPS or Tailscale address. otherwise the review remains generic. Their sending requires the Hermes PK Push extension on each server.")
            }
            Section {
                Button("Retry connection") { Task { await push.configure(connections) } }
                Button("iPhone Notification Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        }.modernList().navigationTitle("Notifications").navigationBarTitleDisplayMode(.inline)
            .task { await push.configure(connections) }
    }
}
