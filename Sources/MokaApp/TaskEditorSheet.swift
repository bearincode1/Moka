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
    /// The draft's images, shared with the form: dropped files wait here until Save, and Cancel throws them away.
    let imageDraft: TaskImageDraft
    private var host: NSHostingView<TaskForm>?
    var hostForTesting: NSView? { host }
    var panelForTesting: NSPanel { panel }

    init(task: TaskRecord? = nil, onSave: @escaping @MainActor (TaskRecord) async throws -> Void) {
        initial = task
        imageDraft = TaskImageDraft(images: task?.images ?? [])
        self.onSave = onSave
    }

    func present(in window: NSWindow) {
        guard window.attachedSheet == nil else { return }
        panel.title = initial == nil ? "New Task" : "Edit Task"
        let view = TaskForm(record: initial ?? TaskRecord(title: ""), isNew: initial == nil, images: imageDraft,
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

/// The images a task draft carries while the sheet is open. Dropped files are read off the main actor, checked, and
/// shown as thumbnails; nothing reaches the store until Save, so Cancel discards them with the rest of the draft.
@MainActor
final class TaskImageDraft: ObservableObject {
    @Published private(set) var images: [TaskImage]
    /// Why the last drop was refused, shown under the drop zone.
    @Published private(set) var message: String?
    /// True while dropped files are still being read, so Save waits for them.
    @Published private(set) var isImporting = false
    private var importsInFlight = 0

    init(images: [TaskImage] = []) { self.images = images }

    /// Reads dropped files off the main actor, then adds the ones that are images within the task's budget.
    func add(filesAt urls: [URL]) {
        guard !urls.isEmpty else { return }
        beginImport()
        Task { @MainActor in
            let loaded: [(String, Data?)] = await Task.detached {
                urls.map { url in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return (url.lastPathComponent, try? Data(contentsOf: url))
                }
            }.value
            for (filename, data) in loaded {
                guard let data else { message = "Could not read \(filename)."; continue }
                add(filename: filename, data: data)
            }
            endImport()
        }
    }

    /// Adds `data` as an attachment when it is an image that still fits the task's budget, and says why not otherwise.
    func add(filename: String, data: Data) {
        guard !data.isEmpty, let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else {
            message = "\(filename) is not an image Moka can read."
            return
        }
        guard TaskImage.totalBytes(images) + data.count <= TaskImage.budgetBytes else {
            message = "\(filename) does not fit: a task holds up to \(TaskImage.budgetBytes / 1_048_576) MB of images."
            return
        }
        images.append(TaskImage(filename: filename, data: data))
        message = nil
    }

    func remove(_ image: TaskImage) {
        images.removeAll { $0.id == image.id }
        message = nil
    }

    /// Marks one more import in flight; drops can overlap, so Save waits until the last one is done.
    func beginImport() { importsInFlight += 1; isImporting = true }
    func endImport() { importsInFlight = max(0, importsInFlight - 1); isImporting = importsInFlight > 0 }
}

/// The form's drop zone: image files dragged in from Finder land here and go to `onDrop`. It draws nothing; the SwiftUI
/// box under it does.
final class TaskImageDropView: NSView {
    var onDrop: (([URL]) -> Void)?
    /// Tells the box when a drag is over it, so it can highlight.
    var onTargeted: ((Bool) -> Void)?
    private var targeted = false { didSet { if targeted != oldValue { onTargeted?(targeted) } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !Self.fileURLs(in: sender.draggingPasteboard).isEmpty else { return [] }
        targeted = true
        return .copy
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { targeted = false }
    override func draggingEnded(_ sender: (any NSDraggingInfo)?) { targeted = false }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = Self.fileURLs(in: sender.draggingPasteboard)
        targeted = false
        guard !urls.isEmpty else { return false }
        drop(urls)
        return true
    }

    /// Hands dropped files to the draft, the way a drag does.
    func drop(_ urls: [URL]) { onDrop?(urls) }

    /// The file URLs a drag carries.
    static func fileURLs(in pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
}

/// `TaskImageDropView` filling the box it overlays, so a drop anywhere on the zone lands on it.
struct TaskImageDropTarget: NSViewRepresentable {
    let onDrop: ([URL]) -> Void
    let onTargeted: (Bool) -> Void

    func makeNSView(context: Context) -> TaskImageDropView {
        let view = TaskImageDropView()
        view.onDrop = onDrop
        view.onTargeted = onTargeted
        return view
    }
    func updateNSView(_ view: TaskImageDropView, context: Context) {
        view.onDrop = onDrop
        view.onTargeted = onTargeted
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TaskImageDropView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }
}

/// A thumbnail's ×, as a real button named after the file for VoiceOver.
struct TaskImageRemoveButton: NSViewRepresentable {
    let filename: String
    let action: () -> Void

    final class Coordinator: NSObject {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func fire() { action() }
    }
    func makeCoordinator() -> Coordinator { Coordinator(action) }

    func makeNSView(context: Context) -> NSButton {
        let symbol = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove \(filename)")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        let button = NSButton(image: symbol ?? NSImage(), target: context.coordinator, action: #selector(Coordinator.fire))
        button.isBordered = false
        button.toolTip = "Remove \(filename)"
        button.setAccessibilityLabel("Remove \(filename)")
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = action
        button.setAccessibilityLabel("Remove \(filename)")
    }
}

private struct TaskForm: View {
    @State var record: TaskRecord
    let isNew: Bool
    @ObservedObject var images: TaskImageDraft
    /// Saves the draft (nil cancels) and closes the sheet; throwing keeps the draft open so the error can be shown.
    let commit: @MainActor (TaskRecord?) async throws -> Void
    /// Called when the inline error appears or clears, so the sheet can resize to the form.
    let onSizeChange: @MainActor () -> Void
    @State private var errorText: String?
    @State private var isSaving = false
    @State private var dropTargeted = false
    @Environment(\.colorScheme) private var scheme
    @State private var themeTick = 0   // bumped when the active theme changes, to re-read `chrome`

    private var chrome: ChromeTheme { _ = themeTick; return ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark) }
    private var isRoast: Bool { _ = themeTick; return DialogRoast.isRoast(dark: scheme == .dark) }
    private var board: String { record.source == .jira ? "Jira" : "Local" }
    private var canSave: Bool {
        !isSaving && !images.isImporting && !record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            field("Title") { FieldText("Task title", text: $record.title, focusOnAppear: true, dictation: true) }
            field("Description") { FieldLongText(text: $record.description, height: 120, label: "Description", dictation: true) }
            field("Images") { imageField }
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
        .onChange(of: images.images.count) { _, _ in onSizeChange() }
        .onChange(of: images.message) { _, _ in onSizeChange() }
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

    /// The drop zone under Description, with the thumbnails of what has been dropped and why a drop was refused.
    private var imageField: some View {
        VStack(alignment: .leading, spacing: UI.Space.s) {
            if !images.images.isEmpty {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: UI.Space.s) {
                        ForEach(images.images) { thumbnail($0) }
                    }
                }
            }
            ZStack {
                RoundedRectangle(cornerRadius: UI.Radius.medium, style: .continuous)
                    .strokeBorder(dropTargeted ? Color(nsColor: chrome.accent) : Color(nsColor: chrome.inputRim),
                                  style: StrokeStyle(lineWidth: dropTargeted ? 1.5 : 1, dash: [5, 4]))
                HStack(spacing: 6) {
                    if images.isImporting { ProgressView().controlSize(.small) }
                    Image(systemName: "photo.badge.plus")
                    Text("Drop images here")
                }
                .font(Font(UI.Font.ui(12)))
                .foregroundStyle(Color(nsColor: chrome.secondaryText))
            }
            .frame(height: 56)
            .overlay {
                TaskImageDropTarget(onDrop: { images.add(filesAt: $0) }, onTargeted: { dropTargeted = $0 })
            }
            if let message = images.message { imageMessageRow(message) }
        }
    }

    private func thumbnail(_ image: TaskImage) -> some View {
        VStack(spacing: 4) {
            if let bitmap = NSImage(data: image.data) {
                Image(nsImage: bitmap)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 72, height: 72)
                    .background(Color(nsColor: chrome.inputFill), in: RoundedRectangle(cornerRadius: UI.Radius.small, style: .continuous))
                    .accessibilityLabel(image.filename)
            }
            HStack(spacing: 2) {
                Text(image.filename)
                    .font(Font(UI.Font.ui(11)))
                    .foregroundStyle(Color(nsColor: chrome.secondaryText))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 64)
                TaskImageRemoveButton(filename: image.filename) { images.remove(image) }
            }
        }
    }

    private func imageMessageRow(_ message: String) -> some View {
        HStack(alignment: .top, spacing: UI.Space.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(nsColor: UI.Status.danger))
            Text(message)
                .font(.system(size: UI.Font.body))
                .foregroundStyle(Color(nsColor: UI.Status.danger))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityLabel(message)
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
        var draft = record
        draft.images = images.images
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
