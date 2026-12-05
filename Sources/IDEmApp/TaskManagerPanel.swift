import AppKit
import SwiftUI
import IDEmCore
import IDEmTasks

@MainActor
final class TaskManagerPanel: ThemedView {
    var onCreate: (() -> Void)?
    var onEdit: ((TaskRecord) -> Void)?
    var onDelete: ((TaskRecord) -> Void)?
    var onMove: ((TaskRecord, TaskStatus) -> Void)?
    var onRequestMoves: ((TaskRecord) -> Void)?
    var onStartSession: ((TaskRecord) -> Void)?
    var onStartFlow: ((TaskRecord) -> Void)?
    /// Offers "Start Flow…" next to "Start Agent Session…" (the Flows plugin is on).
    var flowsAvailable: Bool {
        get { model.flowsAvailable }
        set { model.flowsAvailable = newValue }
    }
    var onStartWorkflow: ((TaskRecord) -> Void)?
    /// Offers "Start Workflow…" beside "Start Flow…" (the Workflows plugin is on).
    var workflowsAvailable: Bool {
        get { model.workflowsAvailable }
        set { model.workflowsAvailable = newValue }
    }
    var onOpenFlow: ((UUID) -> Void)?
    var onOpenWorkflow: ((UUID) -> Void)?
    var onOpenSession: ((UUID) -> Void)?
    var onRefresh: (() -> Void)?
    var onSourceChange: ((TaskSource) -> Void)?

    fileprivate final class Model: ObservableObject {
        @Published var activity: [UUID: [TaskActivity]] = [:]
        @Published var tasks: [TaskRecord] = []
        @Published var source: TaskSource = .local
        @Published var jiraEnabled = false
        @Published var message = ""
        @Published var flowsAvailable = false
        @Published var workflowsAvailable = false
        weak var panel: TaskManagerPanel?
    }

    private let model = Model()

    override init(frame: NSRect) {
        super.init(frame: frame)
        model.panel = self
        let host = NSHostingView(rootView: TaskWorkspace(model: model))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(tasks: [TaskRecord], source: TaskSource, jiraEnabled: Bool, status: String = "") {
        model.tasks = tasks.filter { $0.source == source }
        model.source = source
        model.jiraEnabled = jiraEnabled
        model.message = status
    }

    func configureActivity(_ activity: [UUID: [TaskActivity]]) {
        if model.activity != activity { model.activity = activity }
    }

    func activity(for task: TaskRecord) -> [TaskActivity] {
        model.activity[task.id] ?? []
    }

    func openActivity(_ activity: TaskActivity) {
        switch activity.kind {
        case .flow: onOpenFlow?(activity.id)
        case .workflow: onOpenWorkflow?(activity.id)
        case .session: onOpenSession?(activity.id)
        }
    }

    /// The card's and detail's "Start Flow…" action; ignored while the Flows plugin is off.
    func startFlow(_ task: TaskRecord) {
        guard flowsAvailable else { return }
        onStartFlow?(task)
    }

    /// The card's and detail's "Start Workflow…" action; ignored while the Workflows plugin is off.
    func startWorkflow(_ task: TaskRecord) {
        guard workflowsAvailable else { return }
        onStartWorkflow?(task)
    }

    func showMoveOptions(for task: TaskRecord, statuses: [TaskStatus]) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Move \(task.key)"
        alert.informativeText = "Choose an available status transition."
        for status in statuses { alert.addButton(withTitle: status.title) }
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            guard statuses.indices.contains(index) else { return }
            self?.onMove?(task, statuses[index])
        }
    }
}

private struct TaskWorkspace: View {
    @ObservedObject var model: TaskManagerPanel.Model
    @State private var selection: UUID?
    @State private var draggedID: UUID?
    @State private var dropTarget: TaskStatus?
    @State private var query = ""

    private var matches: [TaskRecord] {
        model.tasks.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.key.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(model.source == .jira ? "Sprint board" : "Task board", systemImage: "rectangle.split.3x1").font(.headline)
                Picker("Source", selection: Binding(get: { model.source }, set: { source in
                    model.panel?.onSourceChange?(source)
                    model.panel?.onRefresh?()
                    query = ""
                    selection = nil
                })) {
                    Text("Local").tag(TaskSource.local)
                    Text("Jira").tag(TaskSource.jira).disabled(!model.jiraEnabled)
                }.labelsHidden().fixedSize()
                Spacer()
                TextField("Find tasks", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 160)
                Button { model.panel?.onRefresh?() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh tasks").accessibilityLabel("Refresh tasks")
                if model.source == .local {
                    Button("New Task", systemImage: "plus") { model.panel?.onCreate?() }
                }
            }.padding(10)
            Divider()
            if !model.message.isEmpty {
                Text(model.message).font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            GeometryReader { geometry in
                let laneWidth = max(186, (geometry.size.width - 54) / 4)
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(TaskStatus.allCases) { status in
                            lane(status, width: laneWidth, height: geometry.size.height - 24)
                                .frame(width: laneWidth)
                        }
                    }
                    .coordinateSpace(name: "taskBoardLanes")
                    .padding(12)
                    .frame(height: geometry.size.height)
                }
            }
        }
    }

    private func lane(_ status: TaskStatus, width: CGFloat, height: CGFloat) -> some View {
        let members = matches.filter { $0.status == status }
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: symbol(status)).foregroundStyle(tint(status))
                Text(status.title).font(.headline)
                Spacer()
                Text(String(members.count)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(members) { task in
                        card(task, laneWidth: width, height: height)
                    }
                    if members.isEmpty {
                        Text(query.isEmpty ? "No tasks" : "No matches")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 16)
                    }
                }.padding(8)
            }
        }
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(dropTarget == status ? Color.accentColor : .primary.opacity(0.09))
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
    }

    private func destination(at point: CGPoint, width: CGFloat, height: CGFloat) -> TaskStatus? {
        guard point.x >= 0, (0...max(0, height)).contains(point.y) else { return nil }
        let index = Int(point.x / (width + 10))
        guard TaskStatus.allCases.indices.contains(index),
              point.x - CGFloat(index) * (width + 10) <= width else { return nil }
        return TaskStatus.allCases[index]
    }

    private func card(_ task: TaskRecord, laneWidth: CGFloat, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(task.key).font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer(minLength: 2)
                if let priority = task.priority { PriorityBadge(priority: priority) }
            }
            Text(task.title).font(.system(size: 14, weight: .semibold)).lineLimit(3)
            if task.statusMappingMissing {
                Label(task.sourceStatusName ?? "Unmapped status", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).help("Unmapped Jira status")
            } else if !task.description.isEmpty {
                Text(task.description).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            if task.assignee != nil || task.sprint != nil {
                Divider()
                HStack(spacing: 8) {
                    if let owner = task.assignee { Label(owner, systemImage: "person.crop.circle") }
                    if let sprint = task.sprint { Label(sprint, systemImage: "flag") }
                    Spacer(minLength: 0)
                }.lineLimit(1).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.activity[task.id] ?? []) { activity in
                Button {
                    model.panel?.openActivity(activity)
                } label: {
                    Label(activity.label, systemImage: activity.needsUser ? "exclamationmark.circle" : "play.circle")
                        .font(.caption)
                        .foregroundStyle(activity.needsUser ? Color.orange : Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(activity.title)
                .accessibilityLabel("\(activity.label), \(activity.title)")
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11).strokeBorder(selection == task.id ? Color.accentColor : .primary.opacity(0.10))
        }
        .shadow(color: .black.opacity(0.07), radius: 2, y: 1)
        .contentShape(Rectangle())
        .onTapGesture { selection = task.id }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { selection = task.id }
        .opacity(draggedID == task.id ? 0.55 : 1)
        .gesture(DragGesture(minimumDistance: 5, coordinateSpace: .named("taskBoardLanes"))
            .onChanged { value in
                draggedID = task.id
                dropTarget = destination(at: value.location, width: laneWidth, height: height)
            }
            .onEnded { value in
                draggedID = nil
                dropTarget = nil
                if let target = destination(at: value.location, width: laneWidth, height: height),
                   target != task.status { model.panel?.onMove?(task, target) }
            })
        .contextMenu {
            Button("Change Status…") { model.panel?.onRequestMoves?(task) }
            if task.source == .local {
                Button("Edit Task…") { model.panel?.onEdit?(task) }
            }
            if model.flowsAvailable {
                Button("Start Flow…") { model.panel?.startFlow(task) }
            }
            if model.workflowsAvailable {
                Button("Start Workflow…") { model.panel?.startWorkflow(task) }
            }
        }
        .popover(isPresented: Binding(get: { selection == task.id }, set: { if !$0 && selection == task.id { selection = nil } })) {
            detail(task).frame(width: 396)
        }
    }

    private func detail(_ task: TaskRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: symbol(task.status))
                    .font(.title3.bold()).foregroundStyle(tint(task.status))
                    .frame(width: 34, height: 34)
                    .background(tint(task.status).opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.source == .jira ? "Jira issue" : "Local task").font(.caption).foregroundStyle(.secondary)
                    Text(task.key).font(.callout.monospaced())
                }
                Spacer()
                if let priority = task.priority { PriorityBadge(priority: priority) }
                Button { selection = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Close details")
            }.padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(task.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                    Button { model.panel?.onRequestMoves?(task) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: symbol(task.status))
                            Text(task.sourceStatusName ?? task.status.title)
                            Image(systemName: "chevron.down").font(.caption2)
                        }.font(.callout.weight(.medium)).padding(.horizontal, 9).padding(.vertical, 5)
                            .background(tint(task.status).opacity(0.12), in: Capsule())
                    }.buttonStyle(.plain).help("Change task status")
                    if let owner = task.assignee { LabeledContent("Assignee", value: owner) }
                    if let sprint = task.sprint { LabeledContent("Sprint", value: sprint) }
                    if task.statusMappingMissing {
                        Text("Configure this Jira status in Settings › Tasks & Jira.").foregroundStyle(.orange)
                    }
                    Divider()
                    Text(task.description.isEmpty ? "No description" : task.description)
                        .foregroundStyle(task.description.isEmpty ? Color.secondary : Color.primary)
                        .textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }.frame(maxHeight: 340).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                if task.source == .local {
                    Button("Edit…") { model.panel?.onEdit?(task) }
                    Menu {
                        Button("Delete Task…", role: .destructive) { model.panel?.onDelete?(task) }
                    } label: { Image(systemName: "ellipsis") }
                    .fixedSize().accessibilityLabel("More task actions")
                } else if let url = task.sourceURL { Link("Open in Jira", destination: url) }
                Spacer()
                if model.flowsAvailable {
                    Button("Start Flow…", systemImage: "arrow.triangle.branch") { model.panel?.startFlow(task) }
                }
                if model.workflowsAvailable {
                    Button("Start Workflow…", systemImage: "point.3.connected.trianglepath.dotted") {
                        model.panel?.startWorkflow(task)
                    }
                }
                Button(task.linkedSessionID == nil ? "Start Agent Session…" : "Open Agent Session", systemImage: "terminal") {
                    if let id = task.linkedSessionID { model.panel?.onOpenSession?(id) }
                    else { model.panel?.onStartSession?(task) }
                }.buttonStyle(.borderedProminent)
            }.padding(14)
        }
    }

    private func symbol(_ status: TaskStatus) -> String {
        switch status {
        case .todo: "circle"
        case .inProgress: "circle.lefthalf.filled"
        case .review: "eye"
        case .done: "checkmark.circle.fill"
        }
    }

    private func tint(_ status: TaskStatus) -> Color {
        switch status {
        case .todo: .secondary
        case .inProgress: .blue
        case .review: .orange
        case .done: .green
        }
    }
}

struct PriorityBadge: View {
    let priority: TaskPriority

    private var style: (icon: String, color: Color) {
        switch priority {
        case .low: ("arrow.down", .teal)
        case .medium: ("equal", .orange)
        case .high: ("chevron.up.2", .red)
        }
    }

    var body: some View {
        Label(priority.rawValue, systemImage: style.icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(style.color)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(style.color.opacity(0.13), in: Capsule())
            .accessibilityLabel("\(priority.rawValue) priority")
    }
}
