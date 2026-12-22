import Foundation

extension AppModel {
    /// The conversation a side chat belongs to. The same key names its cache file and survives a relaunch.
    var sideKey: String? { selected.flatMap { $0.storedID.isEmpty ? nil : key($0.profile, $0.storedID) } }
    var sideChats: [SideChat] { sideKey.map { sides[$0] } ?? [] }
    var unreadSideChats: Int { sideKey.map { sides.unread($0) } ?? 0 }

    /// Side drafts are saved with the other drafts.
    var sideDraft: String {
        get { workspaceDrafts["side-" + draftKey] ?? "" }
        set { workspaceDrafts["side-" + draftKey] = newValue.isEmpty ? nil : newValue; scheduleSave() }
    }

    func askSideQuestion() async {
        let text = sideDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let id = begin(text) else { return }
        sideDraft = ""
        await ask(id, text)
    }

    /// Asks the same question again. The lost one is replaced, so the list keeps a single entry for it.
    func askAgain(_ item: SideChat) async {
        guard !item.isOpen, let chat = sideKey, let id = begin(item.question) else { return }
        sides.remove(item.id, in: chat)
        await ask(id, item.question)
    }

    func removeSideChat(_ item: SideChat) {
        guard let chat = sideKey else { return }
        sides.remove(item.id, in: chat); scheduleSave()
    }

    func markSideChatsRead() {
        guard let chat = sideKey, sides.unread(chat) > 0 else { return }
        sides.markRead(chat); scheduleSave()
    }

    private func begin(_ text: String) -> String? {
        guard let chat = sideKey, selected?.runtimeID.isEmpty == false, state == .connected, socket != nil else { return nil }
        return sides.ask(text, in: chat)
    }

    /// The conversation is captured before the first wait: switching agents never moves a side chat.
    private func ask(_ id: String, _ text: String) async {
        guard let owner = selected, let chat = sideKey, let socket else { return }
        await persistNow()
        do {
            let response = try await socket.call("prompt.btw", ["session_id": .string(owner.runtimeID), "text": .string(text)], sessionProfile: owner.profile)
            guard !response["task_id"].string.isEmpty else { throw RPCFailure("Hermes didn’t confirm the side question.") }
            sides.accepted(id, task: response["task_id"].string, in: chat)
        } catch {
            // A closed connection already marked it as lost.
            if sides[chat].first(where: { $0.id == id })?.state == .sending { sides.failed(id, in: chat) }
        }
        await persistNow()
    }
}
