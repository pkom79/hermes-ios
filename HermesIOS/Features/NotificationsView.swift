import SwiftUI

struct NotificationsView: View {
    let connections: [SavedConnection]
    @State private var push = PushNotifications.shared
    var body: some View {
        AppList {
            Section {
                Label("Alerts", systemImage: "bell.badge")
                    .font(.headline).padding(.vertical, 6)
                Text("Get a notification when an agent needs you, finishes a reply or runs a routine. Tap it to open the chat.")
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
                Text("Previews are encrypted, so only this iPhone can read them. Without an HTTPS or Tailscale address, alerts don’t show a preview. Each server needs the Hermes PK Push extension.")
            }
            Section {
                Button("Try again") { Task { await push.configure(connections) } }
                Button("iPhone notification settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        }.modernList().navigationTitle("Notifications").navigationBarTitleDisplayMode(.inline)
            .task { await push.configure(connections) }
    }
}
