import AppKit
import SwiftUI
import IDEmTasks

@MainActor
final class TaskEditorSheet {
    private let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    private let onSave: (TaskRecord) -> Void
    private let initial: TaskRecord?

    init(task: TaskRecord? = nil, onSave: @escaping (TaskRecord) -> Void) {
        initial = task
        self.onSave = onSave
    }

    func present(in window: NSWindow) {
        panel.title = initial == nil ? "New Task" : "Edit Task"
        let view = TaskForm(record: initial ?? TaskRecord(title: ""), isNew: initial == nil) { [weak self] result in
            guard let self else { return }
            panel.sheetParent?.endSheet(panel)
            if let result { onSave(result) }
        }
        let host = NSHostingView(rootView: view)
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        window.beginSheet(panel) { [self] _ in panel.orderOut(nil) }
    }
}

private struct TaskForm: View {
    @State var record: TaskRecord
    let isNew: Bool
    let finish: (TaskRecord?) -> Void
    @FocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                TextField("Task title", text: $record.title)
                    .font(.title2.weight(.semibold)).textFieldStyle(.plain).focused($titleFocused)
                VStack(alignment: .leading, spacing: 7) {
                    Text("Description").font(.headline)
                    TextEditor(text: $record.description).font(.body)
                        .scrollContentBackground(.hidden).padding(6).frame(height: 102)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.12)) }
                }
                Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 12) {
                    GridRow {
                        Label("Status", systemImage: "circle.dotted")
                        Picker("Status", selection: $record.status) {
                            ForEach(TaskStatus.allCases) { Text($0.title).tag($0) }
                        }.labelsHidden()
                    }
                    GridRow {
                        Label("Priority", systemImage: "flag")
                        Menu {
                            Button("None") { record.priority = nil }
                            ForEach(TaskPriority.allCases, id: \.self) { priority in
                                Button(priority.rawValue) { record.priority = priority }
                            }
                        } label: {
                            if let priority = record.priority { PriorityBadge(priority: priority) }
                            else { Text("None") }
                        }.fixedSize().accessibilityLabel("Priority, " + (record.priority?.rawValue ?? "None"))
                    }
                    GridRow {
                        Label("Assignee", systemImage: "person")
                        TextField("Unassigned", text: optionalText(\TaskRecord.assignee))
                    }
                    GridRow {
                        Label("Sprint", systemImage: "calendar")
                        TextField("No sprint", text: optionalText(\TaskRecord.sprint))
                    }
                }.padding(14).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            }.padding(22)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Create Task" : "Save Changes") { finish(record) }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.padding(14)
        }.frame(width: 470).onAppear { titleFocused = true }
    }

    private func optionalText(_ key: WritableKeyPath<TaskRecord, String?>) -> Binding<String> {
        Binding(get: { record[keyPath: key] ?? "" }, set: { record[keyPath: key] = $0.isEmpty ? nil : $0 })
    }
}
