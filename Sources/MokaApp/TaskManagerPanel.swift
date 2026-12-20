import AppKit
import SwiftUI
import MokaCore
import MokaTasks

@MainActor
final class TaskManagerPanel: ThemedView {
    var onCreate: (() -> Void)?
    var onEdit: ((TaskRecord) -> Void)?
    var onDelete: ((TaskRecord) -> Void)?
    var onMove: ((TaskRecord, TaskStatus) -> Void)?
    var onRequestMoves: ((TaskRecord) -> Void)?
    var onStartSession: ((TaskRecord) -> Void)?
    var onStartWorkflow: ((TaskRecord) -> Void)?
    /// Offers "Run Recipe…" (the Recipes plugin is on).
    var workflowsAvailable: Bool {
        get { model.workflowsAvailable }
        set { model.workflowsAvailable = newValue }
    }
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
        @Published var workflowsAvailable = false
        /// The people filter: `TaskPerson` ids; empty shows everyone.
        @Published var selectedPeople: Set<String> = []
        @Published var currentUserKey: String?
        @Published var avatarImages: [URL: NSImage] = [:]
        weak var panel: TaskManagerPanel?
    }

    private let model = Model()

    override init(frame: NSRect) {
        super.init(frame: frame)
        model.panel = self
        let host = NSHostingView(rootView: TaskWorkspace(model: model).font(Font(UI.Font.ui(UI.Font.base))))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(tasks: [TaskRecord], source: TaskSource, jiraEnabled: Bool, status: String = "") {
        let shown = tasks.filter { $0.source == source }
        if model.source != source { model.selectedPeople = [] }
        model.tasks = shown
        model.source = source
        // Forget people who no longer have tasks here, so a stale filter never empties the board.
        let present = Set(TaskPerson.people(in: shown, me: model.currentUserKey).map(\.id))
        if !model.selectedPeople.isSubset(of: present) { model.selectedPeople.formIntersection(present) }
        model.jiraEnabled = jiraEnabled
        model.message = status
    }

    /// Who is signed in to the source and the assignees' pictures loaded so far.
    func configurePeople(currentUserKey: String?, avatars: [URL: Data]) {
        if model.currentUserKey != currentUserKey { model.currentUserKey = currentUserKey }
        guard Set(avatars.keys) != Set(model.avatarImages.keys) else { return }
        var images = model.avatarImages.filter { avatars[$0.key] != nil }
        for (url, data) in avatars where images[url] == nil { images[url] = NSImage(data: data) }
        model.avatarImages = images
    }

    /// The people filter's selection, for tests.
    var selectedPeople: Set<String> {
        get { model.selectedPeople }
        set { model.selectedPeople = newValue }
    }

    func configureActivity(_ activity: [UUID: [TaskActivity]]) {
        if model.activity != activity { model.activity = activity }
    }

    func activity(for task: TaskRecord) -> [TaskActivity] {
        model.activity[task.id] ?? []
    }

    func openActivity(_ activity: TaskActivity) {
        switch activity.kind {
        case .workflow: onOpenWorkflow?(activity.id)
        case .session: onOpenSession?(activity.id)
        }
    }

    /// The card's and detail's "Run Recipe…" action; ignored while the Recipes plugin is off.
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

/// Colours and type for the board, read from the active theme. Under a Roast theme headings use the heading face;
/// every theme gets its enamels for the lanes (To do lagoon, In progress tangerine, Review plum, Done meadow).
@MainActor struct TaskBoardLook {
    let chrome: ChromeTheme
    let roast: Bool
    let dark: Bool

    init(dark: Bool) {
        self.dark = dark
        chrome = ThemeRegistry.shared.resolvedChrome(dark: dark)
        roast = true   // Folio II: one presentation in every theme
    }

    func color(_ c: NSColor) -> Color { Color(nsColor: c) }
    var text: Color { color(chrome.text) }
    var secondary: Color { color(chrome.secondaryText) }
    var panel: Color { color(chrome.panel) }
    var quietFill: Color { color(chrome.fill) }
    var rim: Color { color(dark ? chrome.rim : chrome.border) }
    /// Cards are Folio documents: the raised paper of the theme.
    var card: Color { color(chrome.document) }
    var hairline: Color { color(chrome.hairline) }
    /// The Folio action colour of the primary button, and its label.
    var primaryFill: Color { color(chrome.action) }
    var primaryText: Color { color(chrome.actionText) }

    static func stripe(_ status: TaskStatus) -> ChromeTheme.Stripe {
        switch status {
        case .todo: .lagoon
        case .inProgress: .tangerine
        case .review: .plum
        case .done: .meadow
        }
    }
    static func stripe(_ priority: TaskPriority) -> ChromeTheme.Stripe {
        switch priority {
        case .low: .lagoon
        case .medium: .marigold
        case .high: .poppy
        }
    }
    func enamel(_ s: ChromeTheme.Stripe) -> Color { color(chrome.enamel(s)) }
    /// The faded-print disc and the ink on it, as on the agents' badges.
    func disc(_ s: ChromeTheme.Stripe) -> Color { color(EnamelDisc.discColour(chrome.enamel(s))) }
    func ink(_ s: ChromeTheme.Stripe) -> Color { color(EnamelDisc.symbolColour(chrome.enamel(s))) }

    func heading(_ size: CGFloat) -> Font {
        Font(UI.Font.heading(size) as CTFont)
    }
    func ui(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> Font { Font(UI.Font.ui(size, weight) as CTFont) }
    func mono(_ size: CGFloat) -> Font { Font(UI.Font.monoUI(size) as CTFont) }
}

/// The Folio action buttons on the board: `primary` on the action colour, otherwise a document-paper button with a
/// hairline rim (the same values as `RoastButton`).
private struct BoardButtonStyle: ButtonStyle {
    let look: TaskBoardLook
    var primary = false
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: UI.Radius.medium, style: .continuous)
        return configuration.label
            .font(look.ui(14, primary ? .semibold : .medium))
            .foregroundStyle(primary ? look.primaryText : look.text)
            .padding(.horizontal, 14).frame(height: RoastButton.height)
            .background(primary ? look.primaryFill : look.card, in: shape)
            .overlay(shape.strokeBorder(primary ? Color.clear : look.hairline, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .contentShape(shape)
    }
}

/// An enamel disc with a symbol, like the sidebars' badges.
private struct EnamelBadge: View {
    let look: TaskBoardLook
    let stripe: ChromeTheme.Stripe
    let symbol: String
    var size: CGFloat = 26
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(look.ink(stripe))
            .frame(width: size, height: size)
            .background(look.disc(stripe), in: Circle())
            .accessibilityHidden(true)
    }
}

private struct TaskWorkspace: View {
    @ObservedObject var model: TaskManagerPanel.Model
    @State private var selection: UUID?
    @State private var draggedID: UUID?
    @State private var dropTarget: TaskStatus?
    @State private var query = ""
    @State private var themeTick = 0
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var scheme

    private var look: TaskBoardLook { _ = themeTick; return TaskBoardLook(dark: scheme == .dark) }

    private var matches: [TaskRecord] {
        TaskPerson.filter(model.tasks, by: model.selectedPeople)
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.key.localizedCaseInsensitiveContains(query) }
    }

    private var people: [TaskPerson] { TaskPerson.people(in: model.tasks, me: model.currentUserKey) }

    private func avatar(_ url: URL?) -> NSImage? { url.flatMap { model.avatarImages[$0] } }

    /// "12 tasks · 3 brewing".
    static func counts(_ tasks: [TaskRecord]) -> String {
        let active = tasks.filter { $0.status == .inProgress }.count
        let total = "\(tasks.count) task\(tasks.count == 1 ? "" : "s")"
        return active > 0 ? "\(total) · \(active) brewing" : total
    }

    var body: some View {
        let look = look
        VStack(spacing: 0) {
            header(look)
            let people = people
            if people.contains(where: { !$0.isUnassigned }) { peopleFilter(people, look: look) }
            if !model.message.isEmpty {
                Label(model.message, systemImage: "info.circle")
                    .font(look.ui(12)).foregroundStyle(look.ink(.marigold))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(look.disc(.marigold).opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 16).padding(.bottom, 6)
            }
            GeometryReader { geometry in
                let laneWidth = max(210, (geometry.size.width - 32 - 36) / 4)
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(TaskStatus.allCases) { status in
                            lane(status, look: look, width: laneWidth, height: geometry.size.height - 28)
                                .frame(width: laneWidth)
                        }
                    }
                    .coordinateSpace(name: "taskBoardLanes")
                    .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 16)
                    .frame(height: geometry.size.height)
                }
            }
        }
        .background(look.panel)
        .tint(look.color(look.chrome.accent))
        .onReceive(NotificationCenter.default.publisher(for: ThemeRegistry.didChange)) { _ in themeTick += 1 }
    }

    // MARK: Header

    private func header(_ look: TaskBoardLook) -> some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(model.source == .jira ? "Sprint" : "Tasks").font(look.heading(22)).foregroundStyle(look.text)
                Text(Self.counts(model.selectedPeople.isEmpty ? model.tasks : TaskPerson.filter(model.tasks, by: model.selectedPeople))).font(look.mono(11)).foregroundStyle(look.secondary).lineLimit(1)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            sourceSwitch(look)
            searchBox(look)
            Button { model.panel?.onRefresh?() } label: {
                Image(nsImage: FolioIcons.image("refresh", size: 18) ?? NSImage()).renderingMode(.template).foregroundStyle(look.secondary)
                    .frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Refresh tasks").accessibilityLabel("Refresh tasks")
            if model.source == .local {
                Button { model.panel?.onCreate?() } label: { Label { Text("New task") } icon: { Image(nsImage: FolioIcons.image("plus", size: 16) ?? NSImage()).renderingMode(.template) } }
                    .buttonStyle(BoardButtonStyle(look: look, primary: true))
            }
        }
        .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 10)
    }

    /// Local / Jira as a quiet segmented track.
    private func sourceSwitch(_ look: TaskBoardLook) -> some View {
        HStack(spacing: 2) {
            ForEach([TaskSource.local, .jira], id: \.self) { source in
                let on = model.source == source
                let enabled = source == .local || model.jiraEnabled
                Button {
                    guard enabled, !on else { return }
                    model.panel?.onSourceChange?(source)
                    model.panel?.onRefresh?()
                    query = ""
                    selection = nil
                    model.selectedPeople = []
                } label: {
                    Text(source == .local ? "Local" : "Jira")
                        .font(look.ui(12, on ? .semibold : .medium))
                        .foregroundStyle(on ? look.text : look.secondary)
                        .padding(.horizontal, 12).frame(height: 24)
                        .background(on ? look.card : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.45)
                .help(enabled ? "" : "Set up Jira in Settings › Tasks & Jira")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(look.quietFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Source")
    }

    /// Everyone with a task on the board as a row of overlapping faces, as on a Jira board: click a face to show only
    /// their tasks, click more to add people, click again to drop them. Unassigned work has its own face at the end.
    private func peopleFilter(_ people: [TaskPerson], look: TaskBoardLook) -> some View {
        let accent = look.color(look.chrome.accent)
        return HStack(spacing: 10) {
            HStack(spacing: -5) {
                ForEach(Array(people.enumerated()), id: \.element.id) { index, person in
                    let on = model.selectedPeople.contains(person.id)
                    Button {
                        if on { model.selectedPeople.remove(person.id) } else { model.selectedPeople.insert(person.id) }
                        selection = nil
                    } label: {
                        PersonAvatar(look: look, name: person.name, image: avatar(person.avatarURL), size: 30,
                                     unassigned: person.isUnassigned)
                            .padding(2)
                            .background(look.panel, in: Circle())
                            .overlay { Circle().strokeBorder(on ? accent : .clear, lineWidth: 2) }
                            .offset(y: on ? -2 : 0)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .zIndex(on ? 1000 : Double(people.count - index))
                    .help(person.help(isMe: person.id == model.currentUserKey))
                    .accessibilityLabel(person.help(isMe: person.id == model.currentUserKey))
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .animation(.easeOut(duration: 0.12), value: model.selectedPeople)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Filter by assignee")
            if let me = model.currentUserKey, people.contains(where: { $0.id == me }) {
                let mine = model.selectedPeople == [me]
                Button { model.selectedPeople = mine ? [] : [me]; selection = nil } label: {
                    Text("Only my tasks")
                        .font(look.ui(12, mine ? .semibold : .medium))
                        .foregroundStyle(mine ? look.primaryText : look.text)
                        .padding(.horizontal, 10).frame(height: 26)
                        .background(mine ? look.primaryFill : look.quietFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(mine ? .isSelected : [])
            }
            if !model.selectedPeople.isEmpty {
                Button { model.selectedPeople = []; selection = nil } label: {
                    Label("Clear filter (\(model.selectedPeople.count))", systemImage: "xmark.circle.fill")
                        .font(look.ui(12, .medium)).foregroundStyle(look.secondary)
                        .frame(height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18).padding(.bottom, 8)
    }

    private func searchBox(_ look: TaskBoardLook) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium)).foregroundStyle(look.secondary)
            TextField("Find tasks", text: $query)
                .textFieldStyle(.plain).font(look.ui(13)).foregroundStyle(look.text)
                .focused($searchFocused)
        }
        .padding(.horizontal, 10).frame(width: 190, height: 30)
        .background(look.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(searchFocused ? look.color(look.chrome.accent) : look.rim, lineWidth: searchFocused ? 1.5 : 1)
        }
    }

    // MARK: Lanes

    private func lane(_ status: TaskStatus, look: TaskBoardLook, width: CGFloat, height: CGFloat) -> some View {
        let members = matches.filter { $0.status == status }
        let stripe = TaskBoardLook.stripe(status)
        let targeted = dropTarget == status
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                EnamelBadge(look: look, stripe: stripe, symbol: symbol(status), size: 24)
                Text(status.title).font(look.heading(16)).foregroundStyle(look.text)
                Spacer()
                Text(String(members.count))
                    .font(look.mono(11)).foregroundStyle(look.ink(stripe))
                    .padding(.horizontal, 7).frame(minWidth: 22, minHeight: 18)
                    .background(look.disc(stripe).opacity(0.7), in: Capsule())
            }
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(members) { task in
                        card(task, look: look, laneWidth: width, height: height)
                    }
                    if members.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: symbol(status)).font(.system(size: 18, weight: .light))
                            Text(query.isEmpty && model.selectedPeople.isEmpty ? "No tasks" : "No matches").font(look.ui(12))
                        }
                        .foregroundStyle(look.secondary.opacity(0.7))
                        .frame(maxWidth: .infinity).padding(.vertical, 22)
                    }
                }.padding(.horizontal, 8).padding(.bottom, 8)
            }
        }
        .background(look.enamel(stripe).opacity(targeted ? 0.14 : (look.dark ? 0.07 : 0.06)),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(alignment: .top) {
            // A short enamel stroke on top of each lane: the board reads as a quiet rainbow from left to right.
            Capsule().fill(look.enamel(stripe).opacity(0.75)).frame(width: 36, height: 3).padding(.top, 4)
                .allowsHitTesting(false)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(targeted ? look.enamel(stripe) : look.rim.opacity(0.6), lineWidth: targeted ? 1.5 : 1)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
    }

    private func destination(at point: CGPoint, width: CGFloat, height: CGFloat) -> TaskStatus? {
        guard point.x >= 0, (0...max(0, height)).contains(point.y) else { return nil }
        let index = Int(point.x / (width + 12))
        guard TaskStatus.allCases.indices.contains(index),
              point.x - CGFloat(index) * (width + 12) <= width else { return nil }
        return TaskStatus.allCases[index]
    }

    // MARK: Cards

    private func card(_ task: TaskRecord, look: TaskBoardLook, laneWidth: CGFloat, height: CGFloat) -> some View {
        let selected = selection == task.id
        let stripe = TaskBoardLook.stripe(task.status)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(task.key).font(look.mono(11)).foregroundStyle(look.secondary)
                Spacer(minLength: 2)
                if let priority = task.priority { PriorityBadge(priority: priority, look: look) }
            }
            Text(task.title).font(look.ui(14, .semibold)).foregroundStyle(look.text).lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            if task.statusMappingMissing {
                Label(task.sourceStatusName ?? "Unmapped status", systemImage: "exclamationmark.triangle")
                    .font(look.ui(12)).foregroundStyle(look.enamel(.marigold)).help("Unmapped Jira status")
            } else if !task.description.isEmpty {
                Text(task.description).font(look.ui(12)).foregroundStyle(look.secondary).lineLimit(2)
            }
            if task.assignee != nil || task.sprint != nil {
                HStack(spacing: 10) {
                    if let owner = task.assignee {
                        HStack(spacing: 5) {
                            PersonAvatar(look: look, name: owner, image: avatar(task.assigneeAvatarURL), size: 20)
                            Text(owner)
                        }
                        .help("Assigned to \(owner)")
                    }
                    if let sprint = task.sprint { Label(sprint, systemImage: "flag") }
                    Spacer(minLength: 0)
                }.lineLimit(1).font(look.ui(11)).foregroundStyle(look.secondary)
            }
            if !(model.activity[task.id] ?? []).isEmpty {
                FlowingChips(spacing: 6) {
                    ForEach(model.activity[task.id] ?? []) { activity in
                        let chip: ChromeTheme.Stripe = activity.needsUser ? .marigold : .tangerine
                        Button {
                            model.panel?.openActivity(activity)
                        } label: {
                            Label(activity.label, systemImage: activity.needsUser ? "exclamationmark.circle.fill" : "play.circle.fill")
                                .font(look.ui(11, .medium)).foregroundStyle(look.ink(chip))
                                .padding(.horizontal, 8).frame(height: 22)
                                .background(look.disc(chip).opacity(0.7), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(activity.title)
                        .accessibilityLabel("\(activity.label), \(activity.title)")
                    }
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(look.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? look.enamel(stripe) : look.rim.opacity(0.8), lineWidth: selected ? 1.5 : 1)
        }
        .shadow(color: .black.opacity(look.dark ? 0.25 : 0.06), radius: 6, y: 2)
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
            if model.workflowsAvailable {
                Button("Run Recipe…") { model.panel?.startWorkflow(task) }
            }
        }
        .popover(isPresented: Binding(get: { selection == task.id }, set: { if !$0 && selection == task.id { selection = nil } })) {
            detail(task, look: look).frame(width: 400)
        }
    }

    // MARK: Detail

    private func detail(_ task: TaskRecord, look: TaskBoardLook) -> some View {
        let stripe = TaskBoardLook.stripe(task.status)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                EnamelBadge(look: look, stripe: stripe, symbol: symbol(task.status), size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.source == .jira ? "Jira issue" : "Local task").font(look.ui(11)).foregroundStyle(look.secondary)
                    Text(task.key).font(look.mono(13)).foregroundStyle(look.text)
                }
                Spacer()
                if let priority = task.priority { PriorityBadge(priority: priority, look: look) }
                Button { selection = nil } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(look.secondary)
                        .frame(width: 24, height: 24).background(look.quietFill, in: Circle())
                }
                .buttonStyle(.plain).accessibilityLabel("Close details")
            }.padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(task.title).font(look.heading(21)).foregroundStyle(look.text).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { model.panel?.onRequestMoves?(task) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: symbol(task.status))
                            Text(task.sourceStatusName ?? task.status.title)
                            Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                        }
                        .font(look.ui(12, .semibold)).foregroundStyle(look.ink(stripe))
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(look.disc(stripe).opacity(0.75), in: Capsule())
                    }.buttonStyle(.plain).help("Change task status")
                    if task.assignee != nil || task.sprint != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            if let owner = task.assignee {
                                HStack(spacing: 8) {
                                    Text("Assignee").font(look.ui(12)).foregroundStyle(look.secondary).frame(width: 64, alignment: .leading)
                                    PersonAvatar(look: look, name: owner, image: avatar(task.assigneeAvatarURL), size: 22)
                                    Text(owner).font(look.ui(13)).foregroundStyle(look.text)
                                }
                            }
                            if let sprint = task.sprint { field("Sprint", sprint, look: look) }
                        }
                    }
                    if task.statusMappingMissing {
                        Text("Configure this Jira status in Settings › Tasks & Jira.")
                            .font(look.ui(12)).foregroundStyle(look.enamel(.marigold))
                    }
                    Text(task.description.isEmpty ? "No description" : task.description)
                        .font(look.ui(13))
                        .foregroundStyle(task.description.isEmpty ? look.secondary : look.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(look.quietFill.opacity(0.7), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    if task.source == .local, !task.images.isEmpty { images(task, look: look) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.bottom, 16)
            }.frame(maxHeight: 360).fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(look.rim.opacity(0.7)).frame(height: 1)
            HStack(spacing: 8) {
                if task.source == .local {
                    Button("Edit…") { model.panel?.onEdit?(task) }.buttonStyle(BoardButtonStyle(look: look))
                    Menu {
                        Button("Delete Task…", role: .destructive) { model.panel?.onDelete?(task) }
                    } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .fixedSize().accessibilityLabel("More task actions")
                } else if let url = task.sourceURL { Link("Open in Jira", destination: url).font(look.ui(13, .medium)) }
                Spacer()
                if model.workflowsAvailable {
                    Button { model.panel?.startWorkflow(task) } label: {
                        Label("Run Recipe…", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .buttonStyle(BoardButtonStyle(look: look))
                }
                Button {
                    if let id = task.linkedSessionID { model.panel?.onOpenSession?(id) }
                    else { model.panel?.onStartSession?(task) }
                } label: {
                    Label(task.linkedSessionID == nil ? "Start Agent Session…" : "Open Agent Session", systemImage: "sparkles")
                }
                .buttonStyle(BoardButtonStyle(look: look, primary: true))
            }.padding(14)
        }
        .background(look.panel)
    }

    /// The task's images under its description: thumbnails that keep their aspect inside a bounded box, each named for
    /// VoiceOver.
    private func images(_ task: TaskRecord, look: TaskBoardLook) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(task.images) { image in
                    if let bitmap = NSImage(data: image.data) {
                        Image(nsImage: bitmap)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 120, height: 120)
                            .background(look.quietFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(look.rim.opacity(0.6), lineWidth: 1)
                            }
                            .accessibilityLabel(image.filename)
                    }
                }
            }
        }
    }

    private func field(_ name: String, _ value: String, look: TaskBoardLook) -> some View {
        HStack(spacing: 8) {
            Text(name).font(look.ui(12)).foregroundStyle(look.secondary).frame(width: 64, alignment: .leading)
            Text(value).font(look.ui(13)).foregroundStyle(look.text)
        }
    }

    private func symbol(_ status: TaskStatus) -> String {
        switch status {
        case .todo: "circle.dashed"
        case .inProgress: "circle.lefthalf.filled"
        case .review: "eye"
        case .done: "checkmark"
        }
    }
}

enum TaskWorkspaceInitials {
    /// "Dani Sanchez" → "DS"; one word → its first two letters.
    static func of(_ name: String) -> String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "_" || $0 == "-" })
        let letters = words.count > 1 ? words.prefix(2).compactMap(\.first).map(String.init).joined() : String(name.prefix(2))
        return letters.uppercased()
    }
}

/// Someone tasks are assigned to, as the board's people filter lists them.
struct TaskPerson: Identifiable, Equatable {
    /// The filter's id for tasks nobody is assigned to.
    static let unassignedID = "moka.unassigned"

    let id: String
    let name: String
    let avatarURL: URL?
    let count: Int

    var isUnassigned: Bool { id == Self.unassignedID }

    func help(isMe: Bool) -> String {
        let tasks = "\(count) task\(count == 1 ? "" : "s")"
        return isUnassigned ? "Unassigned · \(tasks)" : "\(name)\(isMe ? " (you)" : "") · \(tasks)"
    }

    /// Everyone with a task in `tasks`: `me` first, then by name, then a face for unassigned work if there is any.
    static func people(in tasks: [TaskRecord], me: String?) -> [TaskPerson] {
        var found: [String: TaskPerson] = [:]
        var unassigned = 0
        for task in tasks {
            guard let key = task.assigneeKey else { unassigned += 1; continue }
            let known = found[key]
            found[key] = TaskPerson(id: key, name: known?.name ?? task.assignee ?? key,
                                    avatarURL: known?.avatarURL ?? task.assigneeAvatarURL, count: (known?.count ?? 0) + 1)
        }
        let sorted = found.values.sorted { a, b in
            if (a.id == me) != (b.id == me) { return a.id == me }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return unassigned > 0 ? sorted + [TaskPerson(id: unassignedID, name: "Unassigned", avatarURL: nil, count: unassigned)] : sorted
    }

    /// The tasks assigned to any of `selected`; everything when nobody is selected.
    static func filter(_ tasks: [TaskRecord], by selected: Set<String>) -> [TaskRecord] {
        guard !selected.isEmpty else { return tasks }
        return tasks.filter { selected.contains($0.assigneeKey ?? unassignedID) }
    }
}

/// A person's picture in a circle; without one, their initials on an enamel disc that always gets the same colour for
/// the same name.
struct PersonAvatar: View {
    let look: TaskBoardLook
    let name: String
    var image: NSImage?
    var size: CGFloat = 20
    var unassigned = false

    static func stripe(for name: String) -> ChromeTheme.Stripe {
        let stripes = ChromeTheme.Stripe.allCases
        let sum = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return stripes[sum % stripes.count]
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
            } else if unassigned {
                Image(systemName: "person.fill.questionmark")
                    .font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(look.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(look.quietFill)
            } else {
                let stripe = Self.stripe(for: name)
                Text(TaskWorkspaceInitials.of(name))
                    .font(look.ui(max(8, size * 0.4), .bold)).foregroundStyle(look.ink(stripe))
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(look.disc(stripe))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// Lays chips out in rows, wrapping when a row is full.
private struct FlowingChips: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { y += row + spacing; x = 0; row = 0 }
            x += s.width + spacing; row = max(row, s.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, width), height: subviews.isEmpty ? 0 : y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += s.width + spacing; row = max(row, s.height)
        }
    }
}

struct PriorityBadge: View {
    let priority: TaskPriority
    var look: TaskBoardLook = TaskBoardLook(dark: false)

    private var icon: String {
        switch priority {
        case .low: "arrow.down"
        case .medium: "equal"
        case .high: "chevron.up.2"
        }
    }

    var body: some View {
        let stripe = TaskBoardLook.stripe(priority)
        Label(priority.rawValue, systemImage: icon)
            .font(look.ui(11, .semibold))
            .foregroundStyle(look.ink(stripe))
            .padding(.horizontal, 8).frame(height: 20)
            .background(look.disc(stripe).opacity(0.75), in: Capsule())
            .accessibilityLabel("\(priority.rawValue) priority")
    }
}
