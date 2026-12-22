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
                        if push.enabled.contains(connection.id) {
                            Button("Send a test alert") { Task { await push.sendTest(to: connection) } }
                                .font(.subheadline).buttonStyle(.borderless).disabled(push.busy.contains(connection.id))
                                .accessibilityIdentifier("test-alert")
                        }
                    }.padding(.vertical, 4)
                }
            } header: { Text("Your servers") } footer: {
                Text("Each server needs the Hermes PK Push extension.")
            }
            Section {
                Toggle("Show previews", isOn: Binding(get: { push.previews }, set: { value in Task { await push.setPreferences(previews: value) } }))
                    .accessibilityIdentifier("alert-previews")
                Toggle("Routine results", isOn: Binding(get: { push.routines }, set: { value in Task { await push.setPreferences(routines: value) } }))
                    .accessibilityIdentifier("alert-routines")
            } header: { Text("What alerts show") } footer: {
                Text("A preview adds the chat’s name and the first words of a reply. Approvals always show the command. Everything is encrypted, so only this iPhone can read it.")
            }
            Section {
                Button("Check again") { Task { await push.configure(connections) } }
                Button("iPhone notification settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        }.modernList().navigationTitle("Notifications").navigationBarTitleDisplayMode(.inline)
            .task { await push.configure(connections) }
    }
}
