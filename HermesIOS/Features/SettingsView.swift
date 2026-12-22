import SwiftUI

/// « Connexions — the Hermes servers saved on this iPhone.
struct ConnectionsView: View {
    @Bindable var model: AppModel
    @State private var adding = false
    @State private var reconnecting: SavedConnection?
    @State private var removing: SavedConnection?
    @State private var guide = false
    var body: some View {
        AppList {
            Section {
                ForEach(model.connections) { connection in
                    VStack(alignment: .leading, spacing: 9) {
                        Button { Task { await model.activate(connection) } } label: {
                            HStack {
                                Image(systemName: "server.rack").foregroundStyle(AppTheme.accent)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(connection.name).foregroundStyle(.primary)
                                    Text(connection.endpoint.baseURL.host ?? "").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if model.activeConnection?.id == connection.id {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(AppTheme.accent).accessibilityLabel("Active server")
                                }
                            }
                        }
                        HStack {
                            Button("Reconnect") { reconnecting = connection }.font(.caption)
                            Spacer()
                            Button("Remove", role: .destructive) { removing = connection }.font(.caption)
                        }.buttonStyle(.borderless)
                    }.padding(.vertical, 5)
                }
                Button { adding = true } label: { Label("Connect to Hermes", systemImage: "plus") }
            } header: { Text("Your servers") } footer: {
                Text("Each server has its own agents. Removing a connection clears its cache on this phone. Your server data stays intact.").font(.footnote)
            }
            Section {
                Button { guide = true } label: { Label("Tailscale & Hermes Guide", systemImage: "book") }
            }
            if model.demo {
                Section { Button("Exit demo") { model.demo = false; model.selected = nil; model.profiles = []; model.transcript = Transcript() } }
            }
        }.modernList()
            .navigationTitle("Connections").navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $adding) { OnboardingView(model: model, adding: true) }
            .sheet(item: $reconnecting) { OnboardingView(model: model, adding: true, existing: $0) }
            .sheet(isPresented: $guide) { ConnectionGuide() }
            .appConfirm("Remove this connection and its cache from this iPhone?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
                Button("Remove from this iPhone", role: .destructive) {
                    if let connection = removing { Task { await model.removeConnection(connection) } }
                    removing = nil
                }
            }
    }
}

/// « À propos — what the app is, where its code lives, its version.
struct AboutView: View {
    let model: AppModel
    var body: some View {
        AppList {
            Section {
                HStack(spacing: 17) {
                    AgentMark(size: 48)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Hermes PK").font(.system(size: 28, weight: .semibold, design: .rounded))
                        Text("Private mobile client for Hermes Agent").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 14)
            }.listRowBackground(Color.clear)
            Section("Simple, by nature") {
                Label("Native SwiftUI interface", systemImage: "iphone")
                Label("Direct connection to your server", systemImage: "point.3.connected.trianglepath.dotted")
                Label("No Hermes PK account, no telemetry", systemImage: "hand.raised")
            }.font(.subheadline)
            Section {
                Link(destination: URL(string: "https://github.com/pkom79/hermes-ios")!) { Label("Source code", systemImage: "chevron.left.forwardslash.chevron.right") }
                Link(destination: URL(string: "https://hermes-agent.nousresearch.com/docs/")!) { Label("Hermes Documentation", systemImage: "arrow.up.right.square") }
                HStack { Text("Version"); Spacer(); Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0").foregroundStyle(.secondary) }
            } footer: {
                Text("Hermes PK is an independent community client for Hermes Agent from Us Research. The conversations are cached on this device.").font(.footnote)
            }
        }.modernList()
            .navigationTitle("About").navigationBarTitleDisplayMode(.inline)
    }
}
