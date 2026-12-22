import Foundation
import Observation

@MainActor @Observable
final class ShareModel {
    enum Phase: Equatable { case loading, ready, sending, sent, unavailable }

    private(set) var phase = Phase.loading
    private(set) var choices: [AgentDirectory.Choice] = []
    private(set) var files: [AgentHandoff.File] = []
    private(set) var problem: String?
    private(set) var alerts = false
    /// Changing the agent, the message or the files starts a new message. Only an unchanged one keeps its ID.
    var agent: AgentDirectory.Choice? { didSet { if agent != oldValue { handoff = nil; failure = nil } } }
    var message = "" { didSet { if message != oldValue { handoff = nil } } }
    private(set) var failure: String?

    @ObservationIgnored private let items: [NSExtensionItem]
    @ObservationIgnored private let finish: (Bool) -> Void
    @ObservationIgnored private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    @ObservationIgnored private var directory: AgentDirectory?
    @ObservationIgnored private var handoff: AgentHandoff?
    @ObservationIgnored private var sending: Task<Void, Never>?
    private static let lastAgent = "share.agent"

    init(items: [NSExtensionItem], finish: @escaping (Bool) -> Void) { self.items = items; self.finish = finish }

    var canSend: Bool {
        phase == .ready && agent != nil && (!files.isEmpty || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func load() async {
        guard phase == .loading else { return }
        directory = AgentDirectoryStore.read()
        choices = directory?.choices ?? []
        guard !choices.isEmpty else { phase = .unavailable; return }
        agent = directory?.choice(UserDefaults.standard.string(forKey: Self.lastAgent)) ?? directory?.choice(directory?.current) ?? choices.first
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        let shared = await SharedItems.load(items, into: folder)
        files = shared.files; problem = shared.problem
        // The shared link or text first, then room for what the agent should do with it.
        message = shared.text.isEmpty ? "" : shared.text + "\n\n"
        phase = .ready
    }

    func remove(_ file: AgentHandoff.File) {
        guard phase == .ready else { return }
        files.removeAll { $0.id == file.id }; handoff = nil
        try? FileManager.default.removeItem(at: file.url)
    }

    func send() {
        guard canSend, let agent, let directory, let work = handoff ?? AgentHandoff(to: agent, in: directory) else { return }
        handoff = work; failure = nil; phase = .sending
        UserDefaults.standard.set(agent.id, forKey: Self.lastAgent)
        sending = Task {
            do {
                try await work.send(message.trimmingCharacters(in: .whitespacesAndNewlines), files: files)
                alerts = work.alerts; phase = .sent
                try? await Task.sleep(for: .seconds(1.6))
                close(sent: true)
            } catch { failure = error.localizedDescription; phase = .ready }
        }
    }

    func close(sent: Bool = false) {
        sending?.cancel()
        try? FileManager.default.removeItem(at: folder)
        finish(sent)
    }
}
