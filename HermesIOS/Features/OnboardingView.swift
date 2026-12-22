import SwiftUI

struct OnboardingView: View {
    @Bindable var model: AppModel
    var adding = false
    var existing: SavedConnection?
    @Environment(\.dismiss) private var dismiss
    @State private var step = 0
    @State private var address = ""
    @State private var name = "My Hermes"
    @State private var username = ""
    @State private var password = ""
    @State private var token = ""
    @State private var mode = "basic"
    @State private var busy = false
    @State private var error: String?
    @State private var showGuide = false
    private enum Field { case name, address, username, password, token }
    @FocusState private var focus: Field?

    private var ready: Bool {
        !busy && !address.trimmingCharacters(in: .whitespaces).isEmpty && (mode == "basic" ? !password.isEmpty && !username.isEmpty : !token.isEmpty)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 28) {
                            HStack {
                                HStack(spacing: 10) { AgentMark(size: 28); Text("Hermes PK").font(.system(size: 26, weight: .semibold, design: .rounded)) }
                                Spacer()
                                Text(step == 0 && !adding ? "WELCOME" : "SIGN IN").font(.caption2.weight(.semibold)).tracking(2).foregroundStyle(.secondary)
                            }.padding(.top, 14)
                            if step == 0 && !adding {
                                Spacer(minLength: 20)
                                WorkspaceBanner(title: "Hermes on your iPhone", subtitle: "Your agents, chats and tools in one place.")
                                Text("Connect to your Hermes server to pick up where you left off. You can also explore the app with sample chats.")
                                    .foregroundStyle(.secondary).lineSpacing(4)
                                Spacer(minLength: 14)
                                VStack(spacing: 18) {
                                    PrimaryButton(title: "Connect to Hermes") { withAnimation { step = 1 } }
                                    Button("Explore the demo") { model.loadDemo() }
                                        .font(.subheadline).foregroundStyle(.secondary).padding(.bottom, 8)
                                }
                            } else {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(existing == nil ? "Connect to Hermes" : "Sign in").font(.largeTitle).tracking(-1)
                                    Text(existing == nil ? "Open Tailscale on your iPhone, then enter the address of your Hermes server." : "Your chats and drafts on this iPhone stay as they are.")
                                        .foregroundStyle(.secondary).lineSpacing(4)
                                }.padding(.top, existing == nil ? 24 : 4)
                                VStack(alignment: .leading, spacing: 18) {
                                    field("Connection name", text: $name, placeholder: "My Hermes", as: .name, next: .address)
                                    field("Hermes address", text: $address, placeholder: "https://hermes.tailnet.ts.net", as: .address, next: mode == "basic" ? .username : .token)
                                    AppSegmented(title: "Authentication", selection: $mode, options: [(value: "basic", label: "Password"), (value: "token", label: "Token")])
                                    if mode == "basic" {
                                        field("Username", text: $username, placeholder: "admin", as: .username, next: .password)
                                        VStack(alignment: .leading, spacing: 8) {
                                            Text("Password").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                            SecureField("Hermes password", text: $password).textContentType(.password)
                                                .focused($focus, equals: .password).submitLabel(.go).onSubmit { if ready { connect() } }
                                                .accessibilityLabel("Password")
                                                .padding(15).background(AppTheme.background, in: RoundedRectangle(cornerRadius: 14)).id(Field.password)
                                        }
                                    } else {
                                        SecureField("Server session token", text: $token)
                                            .focused($focus, equals: .token).submitLabel(.go).onSubmit { if ready { connect() } }
                                            .padding(15).background(AppTheme.background, in: RoundedRectangle(cornerRadius: 14)).id(Field.token)
                                        Text("The session token of your Hermes server, not a model provider’s key.").font(.caption).foregroundStyle(.secondary)
                                    }
                                }.hermesCard()
                                if let error {
                                    Label(error, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(AppTheme.accent).fixedSize(horizontal: false, vertical: true)
                                }
                                PrimaryButton(title: existing == nil ? "Connect" : "Sign in", symbol: existing == nil ? "link" : "arrow.right", busy: busy) { connect() }
                                    .disabled(!ready)
                                    .accessibilityIdentifier("connect-agent")
                                Button { showGuide = true } label: {
                                    Label("Where can I find this information?", systemImage: "questionmark.circle")
                                        .font(.subheadline).frame(maxWidth: .infinity)
                                }
                                Label("Your sign-in details stay in this iPhone’s Keychain.", systemImage: "lock")
                                    .font(.caption).foregroundStyle(.secondary).lineSpacing(3)
                                Spacer(minLength: 12)
                            }
                        }.padding(.horizontal, 28).frame(maxWidth: 540).frame(minHeight: geo.size.height).frame(maxWidth: .infinity)
                    }.scrollDismissesKeyboard(.interactively).background(AppTheme.background)
                        // The keyboard may come up after the field was chosen, so wait for both.
                        .onChange(of: focus) { reveal(with: proxy) }
                        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in reveal(with: proxy) }
                }
            }
            .toolbar {
                if adding { AppToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
                else if step > 0 { AppToolbarItem(placement: .topBarLeading) { Button { step = 0 } label: { Image(systemName: "arrow.left") } } }
            }
            .sheet(isPresented: $showGuide) { ConnectionGuide() }
            .onAppear {
                if adding { step = 1 }
                if let existing {
                    name = existing.name; address = existing.endpoint.baseURL.absoluteString; mode = existing.mode; username = existing.username ?? ""
                    focus = mode == "token" ? .token : username.isEmpty ? .username : .password
                }
            }
        }.presentationBackground(AppTheme.background)
    }

    private func reveal(with proxy: ScrollViewProxy) {
        guard let focus else { return }
        withAnimation { proxy.scrollTo(focus, anchor: .center) }
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String, as own: Field, next: Field) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            TextField(placeholder, text: text).textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(own == .address ? .URL : .default).textContentType(own == .address ? .URL : own == .username ? .username : nil)
                .focused($focus, equals: own).submitLabel(.next).onSubmit { focus = next }.accessibilityLabel(label)
                .padding(15).background(AppTheme.background, in: RoundedRectangle(cornerRadius: 14)).id(own)
        }
    }

    private func connect() {
        busy = true; error = nil; focus = nil
        Task {
            do {
                let endpoint = try Endpoint(address)
                let connection = SavedConnection(id: existing?.id ?? UUID(), name: name.isEmpty ? "Hermes" : name, endpoint: endpoint, mode: mode)
                try await model.addConnection(connection, username: username, password: password, token: token)
                password = ""; token = ""; dismiss()
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

struct ConnectionGuide: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Connect your server").font(.system(size: 34, design: .default))
                    instruction("1", "Join your private network", "Connect your server and iPhone to the same Tailscale account. Keep Tailscale enabled on the iPhone.")
                    instruction("2", "Set up sign-in", "Set the dashboard username, password and a stable signing secret in the server’s .env file.")
                    Text("HERMES_DASHBOARD_BASIC_AUTH_USERNAME\nHERMES_DASHBOARD_BASIC_AUTH_PASSWORD\nHERMES_DASHBOARD_BASIC_AUTH_SECRET")
                        .font(.system(.caption2, design: .monospaced)).textSelection(.enabled).hermesCard()
                    instruction("3", "Start server", "Use your running gateway’s private URL. For a standalone dashboard, run this command on your server.")
                    Text("hermes serve --host <IP-Tailscale> --port 9119")
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled).hermesCard()
                    Text("Enter the server’s private address in Hermes PK. If you use Tailscale Serve, enter its HTTPS address.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Link("Open the official documentation", destination: URL(string: "https://hermes-agent.nousresearch.com/docs/user-guide/desktop#connecting-to-a-remote-backend")!)
                    Text("Use password sign-in on your private network only. Hermes PK doesn’t change your server’s settings.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(24)
            }.background(AppTheme.background).navigationTitle("Connection").navigationBarTitleDisplayMode(.inline)
                .toolbar { AppToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.presentationBackground(AppTheme.background)
    }
    private func instruction(_ n: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(n).font(.subheadline.weight(.semibold)).frame(width: 30, height: 30).background(AppTheme.accent.opacity(0.1), in: Circle()).foregroundStyle(AppTheme.accent)
            VStack(alignment: .leading, spacing: 6) { Text(title).font(.headline); Text(detail).font(.subheadline).foregroundStyle(.secondary).lineSpacing(3) }
        }
    }
}
