import AppKit
import SwiftUI
import MokaCore
import MokaTasks

/// The shared create/edit task sheet, built from the form kit (`FieldText`, `FieldChoice`, `FieldLongText`) so it looks
/// like every other sheet. A failed save keeps the draft open with the error inline.
@MainActor
final class TaskEditorSheet {
    private let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    private let onSave: @MainActor (TaskRecord) async throws -> Void
    private let initial: TaskRecord?
    private var host: NSHostingView<TaskForm>?
    var hostForTesting: NSView? { host }
    var panelForTesting: NSPanel { panel }

    init(task: TaskRecord? = nil, onSave: @escaping @MainActor (TaskRecord) async throws -> Void) {
        initial = task
        self.onSave = onSave
    }

    func present(in window: NSWindow) {
        guard window.attachedSheet == nil else { return }
        panel.title = initial == nil ? "New Task" : "Edit Task"
        let view = TaskForm(record: initial ?? TaskRecord(title: ""), isNew: initial == nil,
                            commit: { [weak self] draft in
                                guard let self else { return }
                                if let draft { try await self.onSave(draft) }
                                self.panel.sheetParent?.endSheet(self.panel)
                            },
                            onSizeChange: { [weak self] in self?.fitContent() })
        let host = NSHostingView(rootView: view)
        self.host = host
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        window.beginSheet(panel) { [self] _ in panel.orderOut(nil) }
    }

    /// Resizes the panel to the form, which grows when a save fails and the inline error appears.
    private func fitContent() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let host = self.host else { return }
            host.layoutSubtreeIfNeeded()
            self.panel.setContentSize(host.fittingSize)
        }
    }
}

private struct TaskForm: View {
    @State var record: TaskRecord
    let isNew: Bool
    /// Saves the draft (nil cancels) and closes the sheet; throwing keeps the draft open so the error can be shown.
    let commit: @MainActor (TaskRecord?) async throws -> Void
    /// Called when the inline error appears or clears, so the sheet can resize to the form.
    let onSizeChange: @MainActor () -> Void
    @State private var errorText: String?
    @State private var isSaving = false
    @Environment(\.colorScheme) private var scheme
    @State private var themeTick = 0   // bumped when the active theme changes, to re-read `chrome`

    private var chrome: ChromeTheme { _ = themeTick; return ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark) }
    private var isRoast: Bool { _ = themeTick; return DialogRoast.isRoast(dark: scheme == .dark) }
    private var board: String { record.source == .jira ? "Jira" : "Local" }
    private var canSave: Bool { !isSaving && !record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            field("Title") { FieldText("Task title", text: $record.title, focusOnAppear: true, dictation: true) }
            field("Description") { FieldLongText(text: $record.description, height: 120, label: "Description", dictation: true) }
            HStack(alignment: .top, spacing: UI.Space.m) {
                field("Status") { statusPicker }
                field("Priority") { priorityPicker }
            }
            HStack(alignment: .top, spacing: UI.Space.m) {
                field("Assignee") { FieldText("Unassigned", text: optionalText(\TaskRecord.assignee), label: "Assignee") }
                field("Sprint") { FieldText("No sprint", text: optionalText(\TaskRecord.sprint), label: "Sprint") }
            }
            if let errorText { errorRow(errorText) }
            footer.padding(.top, 8)
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 20)
        .frame(width: 520)
        .font(Font(UI.Font.ui(UI.Font.base)))
        .background(Color(nsColor: chrome.panel))
        .tint(Color(nsColor: chrome.accent))
        .onReceive(NotificationCenter.default.publisher(for: ThemeRegistry.didChange)) { _ in themeTick += 1 }
    }

    // MARK: Sections

    /// The form kit's heading: the title in the heading face, the destination under it.
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(isNew ? "New Task" : "Edit Task")
                .font(DialogRoast.headingNSFont(dark: scheme == .dark, size: 20).map { Font($0) } ?? Font(UI.Font.ui(16, .semibold)))
                .foregroundStyle(Color(nsColor: chrome.text))
            Text(isNew ? "Saved to this project's \(board) board." : "\(board) task · \(record.key)")
                .font(Font(UI.Font.ui(13)))
                .foregroundStyle(Color(nsColor: chrome.secondaryText))
        }
    }

    private var footer: some View {
        HStack(spacing: UI.Space.s) {
            if isSaving { ProgressView().controlSize(.small) }
            Spacer()
            if isRoast {
                // One owner of Return and Escape at a time: the Roast buttons here, the SwiftUI shortcuts below otherwise.
                RoastButtonView(kind: .text(quiet: false), title: "Cancel", key: "\u{1b}") { cancel() }
                RoastButtonView(kind: .primary(shortcut: "↩"), title: isNew ? "Create Task" : "Save Changes", key: "\r") { save() }
                    .disabled(!canSave)
            } else {
                Button("Cancel") { cancel() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Create Task" : "Save Changes") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        }
    }

    // MARK: Controls

    private var statusPicker: some View {
        FieldChoice(titles: TaskStatus.allCases.map(\.title),
                    selection: TaskStatus.allCases.firstIndex(of: record.status) ?? 0,
                    label: "Status") { record.status = TaskStatus.allCases[$0] }
    }

    private var priorityPicker: some View {
        FieldChoice(titles: ["None"] + TaskPriority.allCases.map(\.rawValue),
                    selection: (record.priority.flatMap { TaskPriority.allCases.firstIndex(of: $0) } ?? -1) + 1,
                    label: "Priority") { index in
            record.priority = index == 0 ? nil : TaskPriority.allCases[index - 1]
        }
    }

    /// A field of the form kit: its label over the control, which takes the column's width.
    private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Font(UI.Font.ui(12, .medium))).foregroundStyle(Color(nsColor: chrome.secondaryText))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func errorRow(_ message: String) -> some View {
        HStack(alignment: .top, spacing: UI.Space.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(nsColor: UI.Status.danger))
            Text(message)
                .font(Font(UI.Font.ui(UI.Font.body)))
                .foregroundStyle(Color(nsColor: UI.Status.danger))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(UI.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: UI.Status.danger).opacity(0.12), in: RoundedRectangle(cornerRadius: UI.Radius.medium))
        .accessibilityLabel("Could not save the task: \(message)")
    }

    // MARK: Actions

    private func save() {
        DictationController.shared.stop()   // what is saved is what is shown
        guard canSave else { return }
        let hadError = errorText != nil
        isSaving = true
        errorText = nil
        if hadError { onSizeChange() }
        let draft = record
        Task { @MainActor in
            do { try await commit(draft) }
            catch {
                isSaving = false
                errorText = error.localizedDescription
                onSizeChange()
            }
        }
    }

    private func cancel() {
        DictationController.shared.stop()
        Task { @MainActor in _ = try? await commit(nil) }
    }

    private func optionalText(_ key: WritableKeyPath<TaskRecord, String?>) -> Binding<String> {
        Binding(get: { record[keyPath: key] ?? "" }, set: { record[keyPath: key] = $0.isEmpty ? nil : $0 })
    }
}
