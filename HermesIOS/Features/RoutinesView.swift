import SwiftUI

struct RoutinesView: View {
    let model: AppModel
    @State private var creating = false
    @State private var loaded = false
    var body: some View {
        AppList { Group {
            AppIntro("\(model.agent?.title ?? "Hermes") runs these on your server, even when Hermes PK is closed.")
            if model.routines.isEmpty && !loaded && !model.demo {
                SkeletonRows(count: 3)
            } else if model.routines.isEmpty {
                ContentUnavailableView("No routines yet", systemImage: "sun.max", description: Text("Try a morning briefing or a weekly check."))
            }
            ForEach(model.routines) { routine in
                NavigationLink { RoutineDetailView(app: model, routine: routine) } label: {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text(routine.name).font(.headline).lineLimit(1)
                            Spacer(minLength: 8)
                            if routine.paused || routine.completed {
                                Text(routine.completed ? "Completed" : "Paused").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            }
                        }
                        Text(routine.prompt).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        Label(routine.scheduleSummary, systemImage: "clock").font(.caption).foregroundStyle(.secondary)
                        if !routine.paused, let next = routine.nextRunAt {
                            Text("Next: \(next.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(AppTheme.accent)
                        }
                    }.padding(.vertical, 8)
                }.swipeActions(edge: .leading, allowsFullSwipe: false) {
                    Button(routine.paused ? "Resume" : "Pause", systemImage: routine.paused ? "play" : "pause") {
                        Task { await model.toggleRoutine(routine) }
                    }.tint(AppTheme.accent).disabled(model.demo || routine.completed)
                }
            }
            if model.routines.contains(where: { !$0.paused && $0.nextRunAt != nil }) {
                Text("Next runs are shown in this iPhone’s time zone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
}.modernList()
            .navigationTitle("Routines").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                AppToolbarItem(placement: .primaryAction) {
                    Button("New routine", systemImage: "plus") { creating = true }.disabled(model.demo).accessibilityIdentifier("routine.add")
                }
            }
            .task { await model.loadRoutines(); loaded = true }.refreshable { await model.loadRoutines() }
            .sheet(isPresented: $creating) { RoutineEditor(model: model) }
    }
}

struct RoutineEditor: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var prompt = ""
    @State private var schedule = "0 8 * * *"
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            AppForm {
                Section("What should run") {
                    TextField("Routine name", text: $name).accessibilityIdentifier("routine.name")
                    TextField("What should your agent do?", text: $prompt, axis: .vertical).lineLimit(4...8).accessibilityIdentifier("routine.prompt")
                }
                RoutineScheduleFields(schedule: $schedule)
                Section {
                    Label("The result appears in this agent’s main chat.", systemImage: "bubble.left.and.bubble.right")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if let error { Text(error).foregroundStyle(AppTheme.accent) }
            }.modernList()
                .navigationTitle("New routine").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    AppToolbarItem(placement: .cancellationAction) { AppCloseButton { dismiss() }.disabled(busy) }
                    AppToolbarItem(placement: .confirmationAction) { Button(busy ? "Creating…" : "Create") { create() }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || schedule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy).accessibilityIdentifier("routine.create") }
                }
        }.presentationBackground(AppTheme.background).interactiveDismissDisabled(busy)
    }
    private func create() {
        busy = true
        Task {
            do { try await model.createRoutine(name: name.trimmingCharacters(in: .whitespacesAndNewlines), prompt: prompt, schedule: schedule.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() }
            catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

struct RoutineScheduleFields: View {
    @Binding var schedule: String
    @State private var customMode = false
    @State private var advanced = false
    private var parsed: RoutineSchedule? { RoutineSchedule(schedule) }
    private var customized: Bool { customMode || parsed == nil }
    private var wallClock: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
    private var rhythm: Binding<String> {
        Binding {
            customized ? "custom" : parsed!.rhythm.rawValue
        } set: { value in
            guard let selection = RoutineSchedule.Rhythm(rawValue: value) else {
                customMode = true; advanced = true; return
            }
            var current = parsed ?? RoutineSchedule(rhythm: selection)
            current.rhythm = selection
            schedule = current.expression; customMode = false
        }
    }
    var body: some View {
        Section {
            AppPicker(title: "Schedule", selection: rhythm,
                      options: RoutineSchedule.Rhythm.allCases.map { (value: $0.rawValue, label: $0.title) } + [(value: "custom", label: "Custom")],
                      identifier: "routine.rhythm")
            if !customized, let parsed {
                if parsed.rhythm == .weekly {
                    AppPicker(title: "Day", selection: Binding(get: { parsed.weekday }, set: { value in
                        var updated = parsed; updated.weekday = value; schedule = updated.expression
                    }), options: [1, 2, 3, 4, 5, 6, 0].map { (value: $0, label: RoutineSchedule.weekdays[$0].capitalized) })
                }
                if parsed.rhythm == .hourly {
                    AppPicker(title: "At minute", selection: Binding(get: { parsed.minute }, set: { value in
                        var updated = parsed; updated.minute = value; schedule = updated.expression
                    }), options: (0..<60).map { (value: $0, label: String(format: "%02d", $0)) })
                } else {
                    HStack(spacing: 8) {
                        Text("Time")
                        Spacer(minLength: 12)
                        AppPicker(title: "Time", selection: Binding(get: { parsed.hour }, set: { value in
                            var updated = parsed; updated.hour = value; schedule = updated.expression
                        }), options: (0..<24).map { (value: $0, label: String(format: "%02d", $0)) }, showsTitle: false, identifier: "routine.hour")
                        Text(":").foregroundStyle(.secondary)
                        AppPicker(title: "Minute", selection: Binding(get: { parsed.minute }, set: { value in
                            var updated = parsed; updated.minute = value; schedule = updated.expression
                        }), options: (0..<60).map { (value: $0, label: String(format: "%02d", $0)) }, showsTitle: false, identifier: "routine.minute")
                    }.accessibilityElement(children: .contain).accessibilityIdentifier("routine.time")
                }
                Text(parsed.summary).font(.subheadline).foregroundStyle(.secondary)
            }
            // The identifier sits on the label: on the group itself it would also
            // overwrite the identifiers of the revealed fields (routine.rawSchedule).
            DisclosureGroup(isExpanded: $advanced) {
                // One line: a schedule is a single expression, and Return must not insert a newline.
                TextField("Schedule", text: Binding(get: { schedule }, set: { value in
                    schedule = value; customMode = true
                }))
                    .font(.system(.body, design: .monospaced)).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("routine.rawSchedule")
                Text("A cron expression, an interval (every 4h), once (in 30m) or an ISO date. Hermes checks it when you save.")
                    .font(.caption).foregroundStyle(.secondary)
            } label: { Text("Advanced").accessibilityIdentifier("routine.advanced") }
        } header: { Text("When") }
        footer: { Text("Times follow the time zone set in Hermes for this agent, not your iPhone’s.") }
        .onAppear { if !schedule.isEmpty, parsed == nil { advanced = true } }
        .onChange(of: schedule) { _, _ in if !schedule.isEmpty, parsed == nil { advanced = true } }
    }
}
