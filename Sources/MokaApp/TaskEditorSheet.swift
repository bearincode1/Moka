import AppKit
import SwiftUI
import MokaCore
import MokaTasks

/// The shared create/edit task sheet, drawn in Moka's chrome: the title and the description take the space, the
/// metadata sits in a group below them, and a failed save keeps the draft open with the error inline.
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
    @FocusState private var titleFocused: Bool
    @State private var errorText: String?
    @State private var isSaving = false
    @Environment(\.colorScheme) private var scheme
    @State private var themeTick = 0   // bumped when the active theme changes, to re-read `chrome`

    private var chrome: ChromeTheme { _ = themeTick; return ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark) }
    private var isRoast: Bool { _ = themeTick; return DialogRoast.isRoast(dark: scheme == .dark) }
    private var board: String { record.source == .jira ? "Jira" : "Local" }
    private var canSave: Bool { !isSaving && !record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            separator
            VStack(alignment: .leading, spacing: UI.Space.s) {
                titleField
                descriptionField
                metadata
                if let errorText { errorRow(errorText) }
            }.padding(UI.Space.m)
            separator
            footer
        }
        .frame(width: 520)
        .background(Color(nsColor: chrome.panel))
        .tint(Color(nsColor: chrome.accent))
        .onAppear { titleFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: ThemeRegistry.didChange)) { _ in themeTick += 1 }
    }

    // MARK: Sections

    private var header: some View {
        HStack(spacing: UI.Space.m) {
            Image(systemName: "checklist")
                .font(.system(size: UI.Icon.regular, weight: .semibold))
                .foregroundStyle(Color(nsColor: chrome.accent))
                .frame(width: UI.Control.regular, height: UI.Control.regular)
                .background(Color(nsColor: chrome.accent).opacity(0.14), in: RoundedRectangle(cornerRadius: UI.Radius.medium))
            VStack(alignment: .leading, spacing: 1) {
                Text(isNew ? "New Task" : "Edit Task")
                    .font(DialogRoast.headingNSFont(dark: scheme == .dark, size: 17).map { Font($0) } ?? .system(size: UI.Font.title, weight: .semibold))
                    .foregroundStyle(Color(nsColor: chrome.text))
                Text(isNew ? "Saved to this project's \(board) board." : "\(board) task · \(record.key)")
                    .font(.system(size: UI.Font.caption))
                    .foregroundStyle(Color(nsColor: chrome.secondaryText))
            }
            Spacer(minLength: UI.Space.m)
            Label(board, systemImage: "tray.full")
                .font(.system(size: UI.Font.caption, weight: .semibold))
                .foregroundStyle(Color(nsColor: chrome.secondaryText))
                .padding(.horizontal, UI.Space.s)
                .padding(.vertical, UI.Space.xs)
                .background(Color(nsColor: chrome.hover), in: Capsule())
                .accessibilityLabel("Destination board: \(board)")
        }
        .padding(.horizontal, UI.Space.m)
        .padding(.vertical, UI.Space.s)
    }

    private var titleField: some View {
        TextField("Task title", text: $record.title)
            .textFieldStyle(.plain)
            .font(.system(size: UI.Font.title, weight: .semibold))
            .foregroundStyle(Color(nsColor: chrome.text))
            .focused($titleFocused)
            .padding(.horizontal, UI.Space.m)
            .frame(height: UI.Control.header)
            .background { input }
            .accessibilityLabel("Task title")
    }

    private var descriptionField: some View {
        VStack(alignment: .leading, spacing: UI.Space.xs) {
            Text("Description")
                .font(.system(size: UI.Font.caption, weight: .medium))
                .foregroundStyle(Color(nsColor: chrome.secondaryText))
            TextEditor(text: $record.description)
                .font(.system(size: UI.Font.base))
                .foregroundStyle(Color(nsColor: chrome.text))
                .scrollContentBackground(.hidden)
                .padding(UI.Space.s)
                .frame(height: 120)
                .background { input }
                .accessibilityLabel("Description")
        }
    }

    private var metadata: some View {
        Grid(alignment: .leading, horizontalSpacing: UI.Space.m, verticalSpacing: UI.Space.s) {
            GridRow {
                labeled("Status", symbol: "circle.dotted") { statusPicker }
                labeled("Priority", symbol: "flag") { priorityPicker }
            }
            GridRow {
                labeled("Assignee", symbol: "person") {
                    textInput("Unassigned", optionalText(\TaskRecord.assignee)).accessibilityLabel("Assignee")
                }
                labeled("Sprint", symbol: "calendar") {
                    textInput("No sprint", optionalText(\TaskRecord.sprint)).accessibilityLabel("Sprint")
                }
            }
        }
        .padding(UI.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { surface(radius: UI.Radius.large) }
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
        .padding(.horizontal, UI.Space.m)
        .padding(.vertical, UI.Space.m)
    }

    // MARK: Controls

    private var statusPicker: some View {
        ThemedPopUp(titles: TaskStatus.allCases.map(\.title),
                    selection: TaskStatus.allCases.firstIndex(of: record.status) ?? 0) { record.status = TaskStatus.allCases[$0] }
            .padding(.leading, ThemedPopUp.inset)
            .accessibilityLabel("Status, \(record.status.title)")
    }

    private var priorityPicker: some View {
        ThemedPopUp(titles: ["None"] + TaskPriority.allCases.map(\.rawValue),
                    selection: (record.priority.flatMap { TaskPriority.allCases.firstIndex(of: $0) } ?? -1) + 1) { index in
            record.priority = index == 0 ? nil : TaskPriority.allCases[index - 1]
        }
        .padding(.leading, ThemedPopUp.inset)
        .accessibilityLabel("Priority, " + (record.priority?.rawValue ?? "None"))
    }

    private func labeled<C: View>(_ title: String, symbol: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: UI.Space.xs) {
            Label(title, systemImage: symbol)
                .font(.system(size: UI.Font.caption))
                .foregroundStyle(Color(nsColor: chrome.secondaryText))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func textInput(_ placeholder: String, _ text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: UI.Font.base))
            .foregroundStyle(Color(nsColor: chrome.text))
            .padding(.horizontal, UI.Space.s)
            .frame(maxWidth: .infinity, minHeight: UI.Control.small, maxHeight: UI.Control.small)
            .background { input }
    }

    private func errorRow(_ message: String) -> some View {
        HStack(alignment: .top, spacing: UI.Space.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(nsColor: UI.Status.danger))
            Text(message)
                .font(.system(size: UI.Font.body))
                .foregroundStyle(Color(nsColor: UI.Status.danger))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(UI.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: UI.Status.danger).opacity(0.12), in: RoundedRectangle(cornerRadius: UI.Radius.medium))
        .accessibilityLabel("Could not save the task: \(message)")
    }

    private var separator: some View { Rectangle().fill(Color(nsColor: chrome.border)).frame(height: 1) }

    /// Input surface: the shared input fill inside its hairline rim.
    private var input: some View {
        RoundedRectangle(cornerRadius: UI.Radius.medium)
            .fill(Color(nsColor: chrome.inputFill))
            .overlay(RoundedRectangle(cornerRadius: UI.Radius.medium).stroke(Color(nsColor: chrome.inputRim), lineWidth: 1))
    }

    /// Group outline: a rim only, so the inputs inside keep their own fill.
    private func surface(radius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: radius).stroke(Color(nsColor: chrome.inputRim), lineWidth: 1)
    }

    // MARK: Actions

    private func save() {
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
        Task { @MainActor in _ = try? await commit(nil) }
    }

    private func optionalText(_ key: WritableKeyPath<TaskRecord, String?>) -> Binding<String> {
        Binding(get: { record[keyPath: key] ?? "" }, set: { record[keyPath: key] = $0.isEmpty ? nil : $0 })
    }
}

/// The chrome's own flat pop-up button, so the sheet's choices look like every other drop-down in Moka.
private struct ThemedPopUp: NSViewRepresentable {
    /// The pop-up keeps 5pt of its own bezel inset, so it draws itself that much to the left of the space SwiftUI gives it.
    static let inset: CGFloat = 5

    let titles: [String]
    let selection: Int
    let onSelect: (Int) -> Void

    func makeNSView(context: Context) -> FlatPopUpButton {
        let popup = FlatPopUpButton(pullsDown: false)
        popup.font = UI.Font.base()
        // Stretch to the column like the text inputs beside it instead of hugging the longest title.
        popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        popup.target = context.coordinator
        popup.action = #selector(Coordinator.selected(_:))
        return popup
    }

    func updateNSView(_ popup: FlatPopUpButton, context: Context) {
        if popup.itemTitles != titles {
            popup.removeAllItems()
            popup.addItems(withTitles: titles)
        }
        if popup.indexOfSelectedItem != selection { popup.selectItem(at: selection) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    final class Coordinator: NSObject {
        private let onSelect: (Int) -> Void
        init(onSelect: @escaping (Int) -> Void) { self.onSelect = onSelect }
        @objc func selected(_ sender: NSPopUpButton) { onSelect(sender.indexOfSelectedItem) }
    }
}
