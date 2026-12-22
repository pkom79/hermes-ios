import SwiftUI

struct SkillEditorView: View {
    let tools: NativeToolSession
    var skill: JSONValue?
    var refreshed: () async -> Void
    @State private var name = ""
    @State private var content = ""
    @State private var original = ""
    @State private var source = ""
    @State private var mode = "write"
    @State private var loaded = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            AppForm {
                if skill == nil { AppSegmented(title: "Add", selection: $mode, options: [(value: "write", label: "Write"), (value: "install", label: "Install")]) }
                if mode == "install" {
                    TextField("Skill source or ID", text: $source).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("Hermes checks the skill before installing it.").font(.caption).foregroundStyle(.secondary)
                } else {
                    TextField("Name", text: $name).disabled(skill != nil).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextEditor(text: $content).font(.body.monospaced()).frame(minHeight: 260)
                }
                ToolFeedback(tools: tools)
            }.modernList().navigationTitle(skill == nil ? "Add a skill" : "Edit skill")
                .toolbar {
                    AppToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    AppToolbarItem(placement: .confirmationAction) {
                        Button(mode == "install" ? "Install" : "Save") { Task { await save() } }
                            .disabled(tools.busy || !loaded || (mode == "install" ? source.isEmpty : name.isEmpty || content.isEmpty))
                    }
                }.task {
                    name = skill?["name"].string ?? ""
                    if skill != nil {
                        await tools.perform { content = try await tools.request("/api/skills/content", query: [URLQueryItem(name: "name", value: name)])["content"].string; original = content; loaded = true }
                    } else { content = "---\nname: my-skill\ndescription: What this skill does.\n---\n\n# Instructions\n"; loaded = true }
                }
        }.presentationBackground(AppTheme.background).interactiveDismissDisabled(tools.busy)
    }
    private func save() async {
        await tools.perform {
            if mode == "install" {
                let previous = Set(try await tools.request("/api/skills").array.map { $0["name"].string })
                let result = try await tools.request("skills.manage", body: ["action": "install", "query": .string(source)], rpc: true)
                let installed = try await tools.request("/api/skills").array.map { $0["name"].string }
                guard result["installed"].bool, installed.contains(where: { !previous.contains($0) }) else { throw RPCFailure("Nothing new was installed. Check the source, or whether you already have this skill.") }
            } else {
                if skill != nil {
                    let latest = try await tools.request("/api/skills/content", query: [URLQueryItem(name: "name", value: name)])
                    guard latest["content"].string == original else { throw RPCFailure("This skill changed somewhere else. Reopen it before saving.") }
                }
                _ = try await tools.request(skill == nil ? "/api/skills" : "/api/skills/content", method: skill == nil ? "POST" : "PUT", body: ["name": .string(name), "content": .string(content)])
            }
            await refreshed(); dismiss()
        }
    }
}
