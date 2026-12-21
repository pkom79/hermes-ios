import SwiftUI

enum AppTheme {
    static let blue = Color(red: 0.15, green: 0.15, blue: 0.87)
    static let accent = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.67, green: 0.69, blue: 1, alpha: 1) : UIColor(red: 0.09, green: 0.09, blue: 0.84, alpha: 1) })
    static let background = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.035, green: 0.039, blue: 0.125, alpha: 1) : UIColor(white: 0.98, alpha: 1) })
    static let surface = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.085, green: 0.09, blue: 0.19, alpha: 1) : .white })
    static let muted = Color.secondary
    static let line = Color.primary.opacity(0.08)
    static let colors: [Color] = [accent, Color(red: 0.3, green: 0.43, blue: 0.35), Color(red: 0.44, green: 0.39, blue: 0.59), Color(red: 0.38, green: 0.48, blue: 0.62)]
    static func color(_ name: String) -> Color { colors[name.utf8.reduce(0) { ($0 + Int($1)) % colors.count }] }

    @MainActor static func configureNavigationBars() {
        UINavigationBar.appearance().largeTitleTextAttributes = [.font: UIFont.preferredFont(forTextStyle: .largeTitle)]
    }
}

/// Closes the sheet presented over the chat, from any depth of its navigation stack.
/// Always equal: it only ever clears the chat's sheet, so updates never invalidate readers.
struct ReturnToChat: Equatable, Sendable {
    let action: @MainActor @Sendable () -> Void
    @MainActor func callAsFunction() { action() }
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
    @Entry var returnToChat: ReturnToChat? = nil
}

struct AgentMark: View {
    var size: CGFloat = 52
    var color: Color = AppTheme.accent
    var body: some View {
        Image("HermesWing").resizable().renderingMode(.template).scaledToFit()
            .foregroundStyle(color).frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct WorkspaceBanner: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.largeTitle.weight(.semibold).width(.condensed)).tracking(-0.8)
            Text(subtitle).font(.subheadline)
        }
        .foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
        .padding(.trailing, 65).padding(22).frame(maxWidth: .infinity, minHeight: 148, alignment: .leading)
        .background(alignment: .trailing) {
            AgentMark(size: 190, color: .white.opacity(0.36)).rotationEffect(.degrees(19)).offset(x: 40)
        }
        .background(LinearGradient(colors: [AppTheme.blue, Color(red: 0.25, green: 0.25, blue: 0.96)], startPoint: .leading, endPoint: .trailing))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

struct AgentAvatar: View {
    @Environment(AppModel.self) private var model
    let name: String
    var size: CGFloat = 48
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.34).fill(AppTheme.color(name).opacity(0.12))
            if let image = model.avatars[name] {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
            } else if name == "default" { AgentMark(size: size * 0.64) }
            else {
                Image(systemName: name == "research" ? "sparkle.magnifyingglass" : name == "studio" ? "pencil.and.outline" : "sparkle")
                    .font(.system(size: size * 0.42, weight: .medium)).foregroundStyle(AppTheme.color(name))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct RoundButton: View {
    var symbol: String
    var label: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44).background(AppTheme.surface, in: Circle())
                .overlay(Circle().strokeBorder(AppTheme.line))
        }.foregroundStyle(.primary).accessibilityLabel(label)
    }
}

struct PrimaryButton: View {
    var title: String
    var symbol: String = "arrow.right"
    var busy = false
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack {
                Spacer()
                Text(title).fontWeight(.semibold)
                if busy { ProgressView().tint(.white) }
                else { Image(systemName: symbol) }
                Spacer()
            }.padding(.vertical, 18).background(AppTheme.blue, in: RoundedRectangle(cornerRadius: 16))
        }.foregroundStyle(.white).disabled(busy)
    }
}

struct ConnectionIndicator: View {
    let model: AppModel
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(model.state == .connected ? Color.green.opacity(0.8) : Color.orange).frame(width: 5, height: 5)
            Text(model.demo ? "Interactive demo" : model.state == .connected ? "Connected to Hermes" : model.state == .signInRequired ? "Sign in again" : model.state == .connecting ? "Reconnecting…" : "Offline · Draft saved")
                .font(.caption).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }
}

extension View {
    @ViewBuilder func chatScrollAnchors() -> some View {
        if #available(iOS 18.0, *) {
            self.defaultScrollAnchor(.bottom).defaultScrollAnchor(.top, for: .alignment)
        } else {
            self.defaultScrollAnchor(.bottom)
        }
    }
    /// Inset, rounded cards on the app background (rows keep the system grouped surface, which matches `AppTheme.surface`).
    func modernList() -> some View {
        listStyle(.insetGrouped).scrollContentBackground(.hidden).background(AppTheme.background)
            .environment(\.defaultMinListRowHeight, 54).listSectionSpacing(.custom(20)).toggleStyle(AppToggleStyle())
            .appNavigationBar()
    }
    func barBackground() -> some View { background(AppTheme.background) }
    func sheetChrome() -> some View { presentationDragIndicator(.visible).presentationCornerRadius(30).presentationBackground(AppTheme.background) }
    func hermesCard() -> some View {
        padding(20).background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(AppTheme.line))
            .frame(maxWidth: 560).frame(maxWidth: .infinity)
    }
}
