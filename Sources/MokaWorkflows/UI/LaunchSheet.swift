import AppKit
import MokaAgents
import MokaCodeReview
import MokaCore
import MokaTasks

/// "Run <recipe>": the recipe's inputs, an optional title, the base commit, the agent for every role (overridable for
/// this run), and the plan's issues. Start is disabled while the plan has errors.
/// What a launch sheet hands the next one when the user picks another recipe in it.
public struct LaunchCarry: Equatable, Sendable {
    public var title: String
    /// The text of the recipe's task input (`task`, else its first prompt).
    public var task: String?
    public var taskOrigin: TaskOrigin?
    public init(title: String, task: String?, taskOrigin: TaskOrigin?) {
        self.title = title; self.task = task; self.taskOrigin = taskOrigin
    }
}

@MainActor public final class LaunchSheet: NSObject {
    /// Plans the launch for the entered inputs and this run's role choices (role id → profile and model).
    public typealias Planner = (_ inputs: [String: String], _ roleChoices: [String: FlowStageChoice]) -> LaunchPlan

    public var onStart: ((LaunchRequest) -> Void)?
    /// The task the run starts from (Task Manager › Start Workflow…), kept on the run.
    public private(set) var taskOrigin: TaskOrigin?

    private let entry: RecipeEntry
    private let planner: Planner
    private let role: (String) -> WorkflowRole?
    private let profiles: [AgentProfile]
    private let advertisedModels: (String) -> [String]
    private let baseCommit: String
    /// The roles the recipe runs, in recipe order (unknown roles have no row; the plan reports them).
    private let roleIDs: [String]
    /// Each role's agent before this run's choices.
    private let plannedAgents: [String: ResolvedAgent]
    private static let agentDefault = "Agent default"
    /// The reviewer hint (Settings › Workflows): off, or the roles that judge and the roles that write.
    private let suggestReviewers: Bool
    private let verifiedProfiles: Set<String>
    private let reviewingRoles: [String]
    private let writingRoles: [String]
    private var hints: [String: (row: NSGridRow, label: NSTextField, button: WorkflowButton)] = [:]
    private var suggestions: [String: ResolvedAgent] = [:]

    private let panel: NSPanel
    private let titleBox = FieldTextBox(placeholder: "Title (optional)")
    private var titleField: NSTextField { titleBox.field }
    private let root = RoastSheetRoot()
    private let heading = lineLabel("", font: RV.sans(UI.Font.title, .semibold), color: RV.text)
    private var observer: RoastAppearanceObserver?
    private var startTwin: RoastButtonTwin!
    private var cancelTwin: RoastButtonTwin!
    private var inputFields: [String: InputField] = [:]
    private(set) var popups: [String: FieldPopUpButton] = [:]
    private(set) var models: [String: FieldSuggestBox] = [:]
    private let baseLabel = lineLabel(font: RV.mono(11), color: RV.secondary)
    private let warning = WrapLabel("", font: RV.sans(UI.Font.body), color: RV.orange)
    private let issuesStack = NSStackView()
    private let startButton = WorkflowButton(title: "Start", style: .primary, target: nil, action: nil)
    /// For a recipe with an approval gate: its specs are reviewed in a draft pull/merge request instead of only in Moka.
    /// On by default when a gate of the recipe says `reviewIn: draftPR`.
    private let specReviewSwitch = WorkflowSwitch(title: "Review the spec in a draft PR", target: nil, action: nil)
    /// How review feedback on the run's request will be fixed; the anchor gets it when the run enters review.
    private let fixModePopup: NSPopUpButton = {
        let p = NSPopUpButton(frame: .zero, pullsDown: false)
        for m in FixMode.allCases { p.addItem(withTitle: m.title) }
        p.selectItem(at: FixMode.allCases.firstIndex(of: .prepare) ?? 0)
        p.toolTip = FixMode.tip
        return p
    }()
    private var fixMode: FixMode {
        let i = fixModePopup.indexOfSelectedItem
        return FixMode.allCases.indices.contains(i) ? FixMode.allCases[i] : .prepare
    }
    private let hasGate: Bool
    private static var presented: [LaunchSheet] = []
    /// For a recipe that runs the project's test command: how its tests will run, and Set… when no command is set.
    private let testCommand: String
    private let onSetTestCommand: (() -> Void)?
    /// One line that truncates: a wrapping label has no width of its own, so next to the row's spacer it collapsed to
    /// a sliver and wrapped one letter per line, making the sheet taller than the screen.
    private let testCommandLabel = lineLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
    private let setTestCommandButton = WorkflowButton(title: "Set…", style: .secondary, size: .small, target: nil, action: nil)
    private var testCommandRow: NSView?

    /// Another recipe was chosen in the heading's menu: the host opens its sheet and applies the carry.
    public var onSwitchRecipe: ((RecipeEntry, LaunchCarry) -> Void)?
    public var entryID: String { entry.id }
    /// The recipes the heading's menu offers (those that can run); empty when there is no choice to make.
    private let recipes: [RecipeEntry]
    private let recipeMenu = FieldPopUpButton()

    public init(entry: RecipeEntry, recipes: [RecipeEntry] = [], planner: @escaping Planner, role: @escaping (String) -> WorkflowRole?,
                profiles: [AgentProfile], advertisedModels: @escaping (String) -> [String],
                isDirty: @escaping () async -> Bool, baseCommit: String,
                suggestReviewers: Bool = false, verifiedProfiles: Set<String> = [],
                testCommand: String = "", onSetTestCommand: (() -> Void)? = nil) {
        self.entry = entry
        self.testCommand = testCommand
        self.onSetTestCommand = onSetTestCommand
        let runnable = recipes.filter { $0.recipe != nil && !$0.isShadowed }
        self.recipes = runnable.count > 1 ? runnable : []
        self.suggestReviewers = suggestReviewers
        self.verifiedProfiles = verifiedProfiles
        reviewingRoles = entry.recipe.map { ReviewerHint.reviewingRoles($0, role: role) } ?? []
        writingRoles = entry.recipe.map { ReviewerHint.writingRoles($0, role: role) } ?? []
        self.planner = planner
        self.role = role
        self.profiles = profiles
        self.advertisedModels = advertisedModels
        self.baseCommit = baseCommit
        var ids: [String] = []
        for node in entry.recipe?.allNodes ?? [] {
            if let id = LaunchPlanner.roleID(node), !ids.contains(id), role(id) != nil { ids.append(id) }
        }
        roleIDs = ids
        var gates: [ApprovalNode] = []
        for node in entry.recipe?.allNodes ?? [] { if case .approval(let a) = node { gates.append(a) } }
        hasGate = !gates.isEmpty
        specReviewSwitch.state = gates.contains { $0.reviewIn == .draftPR } ? .on : .off
        plannedAgents = planner([:], [:]).agents
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.title = "Run \(entry.name)"
        build()
        updateStart()
        Task { [weak self] in
            let dirty = await isDirty()
            guard let self else { return }
            self.warning.stringValue = Self.dirtyWarning
            self.warning.isHidden = !dirty
            self.fitToContent()
        }
    }

    /// What the sheet says about the tests of a recipe that runs the project's test command.
    public static func testCommandLine(_ command: String) -> String {
        let c = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return c.isEmpty ? "No test command: the validator agent will run the tests." : "Tests run as \(c)"
    }

    /// Whether a step's command or a command block of the recipe runs `{{project.testCommand}}`. A prompt that only
    /// mentions it does not count: an agent runs that step whatever the setting.
    public static func usesTestCommand(_ recipe: WorkflowRecipe) -> Bool {
        let texts: [String] = recipe.allNodes.compactMap { node -> String? in
            switch node {
            case .step(let s): return s.command
            case .command(let c): return c.run
            default: return nil
            }
        }
        return texts.contains { TemplateRenderer.references(in: $0).contains(.project("testCommand")) }
    }

    static let dirtyWarning = "▲  Your checkout has uncommitted changes. The run starts from the last commit and will not see them."

    // MARK: Pure logic

    private var inputs: [String: String] {
        var values: [String: String] = [:]
        for (name, field) in inputFields {
            let v = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { values[name] = v }
        }
        return values
    }

    private func selectedProfileID(_ role: String) -> String? { popups[role]?.selectedItem?.representedObject as? String }

    func modelChoices(for role: String) -> [String] { Array(models[role]?.suggestions.dropFirst() ?? []) }

    private func modelText(for role: String) -> String {
        let text = (models[role]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text == Self.agentDefault ? "" : text
    }

    /// The roles whose row differs from the planned agent: this run's choices.
    var roleChoices: [String: FlowStageChoice] {
        var choices: [String: FlowStageChoice] = [:]
        for id in roleIDs {
            guard let profile = selectedProfileID(id) else { continue }
            let model = modelText(for: id)
            let planned = plannedAgents[id]
            if profile != planned?.profileID || model != (planned?.model ?? "") {
                choices[id] = FlowStageChoice(profileID: profile, model: model.isEmpty ? nil : model)
            }
        }
        return choices
    }

    private var plan: LaunchPlan { planner(inputs, roleChoices) }

    public var request: LaunchRequest? {
        guard let recipe = entry.recipe else { return nil }
        let inputs = self.inputs
        let plan = planner(inputs, roleChoices)
        guard plan.canStart else { return nil }
        return LaunchRequest(recipe: recipe, recipeText: entry.text, scope: entry.scope, title: title(recipe, inputs),
                             inputs: inputs, agents: plan.agents, taskOrigin: taskOrigin,
                             specReviewInPR: hasGate && specReviewSwitch.state == .on, fixMode: fixMode)
    }

    /// Starting from a task: its title, its text in the input named `task` (else the first prompt input), its origin.
    public func prefill(from task: TaskRecord) {
        taskOrigin = task.origin
        titleField.stringValue = task.title
        if let name = Self.taskInputName(entry.recipe) {
            inputFields[name]?.value = task.description.isEmpty ? task.title : task.title + "\n\n" + task.description
        }
        updateStart()
    }

    /// The input a task's text goes in: the one named `task`, else the first `prompt` input in the sheet's (name) order.
    static func taskInputName(_ recipe: WorkflowRecipe?) -> String? {
        guard let inputs = recipe?.inputs else { return nil }
        if inputs["task"] != nil { return "task" }
        return inputs.keys.sorted().first { inputs[$0]?.kind == .prompt }
    }

    /// The title field, else the first line of the first prompt input (at most 60 characters), else the recipe's name.
    private func title(_ recipe: WorkflowRecipe, _ inputs: [String: String]) -> String {
        let typed = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        let prompt = recipe.inputs.sorted { $0.key < $1.key }.first { $0.value.kind == .prompt }.flatMap { inputs[$0.key] }
        guard let first = prompt?.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespaces),
              !first.isEmpty else { return entry.name }
        return first.count > 60 ? String(first.prefix(59)) + "…" : first
    }

    /// Puts what another sheet carried into this one.
    public func apply(_ carry: LaunchCarry) {
        taskOrigin = carry.taskOrigin
        titleField.stringValue = carry.title
        if let task = carry.task, let name = Self.taskInputName(entry.recipe) { inputFields[name]?.value = task }
        updateStart()
    }

    private var carry: LaunchCarry {
        LaunchCarry(title: titleField.stringValue, task: Self.taskInputName(entry.recipe).flatMap { inputFields[$0]?.value },
                    taskOrigin: taskOrigin)
    }

    @objc private func recipeChosen(_ sender: NSPopUpButton) {
        guard let id = sender.selectedItem?.representedObject as? String, id != entry.id,
              let next = recipes.first(where: { $0.id == id }) else { return }
        let carried = carry
        close()
        onSwitchRecipe?(next, carried)
    }

    private var map: RecipeMapView?

    // MARK: Test hooks

    var recipeTitles: [String] { recipes.isEmpty ? [] : recipeMenu.itemArray.map(\.title) }
    var selectedRecipeID: String? { recipes.isEmpty ? nil : recipeMenu.selectedItem?.representedObject as? String }
    func chooseRecipeForTesting(_ id: String) {
        guard let i = recipeMenu.itemArray.firstIndex(where: { $0.representedObject as? String == id }) else { return }
        recipeMenu.selectItem(at: i)
        recipeChosen(recipeMenu)
    }

    var titleText: String { get { titleField.stringValue } set { titleField.stringValue = newValue; updateStart() } }
    var isStartEnabled: Bool { startTwin.isEnabled }
    var visibleButtonsForTesting: [NSButton] { [cancelTwin.visible, startTwin.visible] }
    var headingFontForTesting: NSFont { heading.font ?? RV.sans(12) }
    var rootForTesting: NSView { root }
    var fixModeTitles: [String] { fixModePopup.itemTitles }
    func chooseFixModeForTesting(_ mode: FixMode) { fixModePopup.selectItem(at: FixMode.allCases.firstIndex(of: mode) ?? 0) }
    var specReviewVisible: Bool { hasGate && !specReviewSwitch.isHidden }
    var specReviewTitle: String { specReviewSwitch.title }
    var specReviewOn: Bool {
        get { specReviewSwitch.state == .on }
        set { specReviewSwitch.state = newValue ? .on : .off }
    }
    var warningVisible: Bool { !warning.isHidden }
    var warningText: String { warning.stringValue }
    /// The tests line; nil when the recipe does not run the project's test command.
    var testCommandText: String? { testCommandRow == nil ? nil : testCommandLabel.stringValue }
    var setTestCommandShown: Bool { testCommandRow != nil && !setTestCommandButton.isHidden }
    func tapSetTestCommand() { setTestCommandTapped() }
    var baseText: String { baseLabel.stringValue }
    var inputNames: [String] { inputFields.keys.sorted() }
    var issueTexts: [String] { issuesStack.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue } }
    /// The recipe map's nodes, in reading order; empty when the sheet shows no map.
    var mapNodeIDs: [String] { map?.nodeIDs ?? [] }
    var mapHeight: CGFloat { map?.frame.height ?? 0 }
    var contentHeight: CGFloat { panel.contentView?.frame.height ?? 0 }
    var fittingHeight: CGFloat { naturalHeight }
    /// Whether Start lies inside the sheet's content.
    var startIsVisible: Bool {
        guard let row = buttonRow else { return false }
        root.layoutSubtreeIfNeeded()
        let f = row.convert(row.bounds, to: root)
        return f.minY >= 0 && f.maxY <= root.bounds.height + 0.5
    }
    /// `role · access · profile · model` per row.
    var roleRows: [String] {
        roleIDs.map { id in
            let access = role(id)?.access == .write ? "write" : "read-only"
            let model = modelText(for: id)
            return "\(id) · \(access) · \(selectedProfileID(id) ?? "") · \(model.isEmpty ? Self.agentDefault : model)"
        }
    }

    func inputValue(_ name: String) -> String? { inputFields[name]?.value }

    func setInput(_ name: String, _ value: String) {
        inputFields[name]?.value = value
        updateStart()
    }

    func tapStart() { startTapped() }
    func hintText(for role: String) -> String? {
        guard let h = hints[role], !h.row.isHidden else { return nil }
        return h.label.stringValue
    }
    func suggestionTitle(for role: String) -> String? {
        guard let h = hints[role], !h.row.isHidden, !h.button.isHidden else { return nil }
        return h.button.title
    }
    func tapUseSuggestion(for role: String) { useSuggestion(role) }

    // MARK: Reviewer hint

    static func hintText(writer: String) -> String { "Same agent and model as \(writer). A different model often catches more." }

    /// The agent a row shows now.
    private func currentAgent(_ role: String) -> ResolvedAgent? {
        guard let profile = selectedProfileID(role) else { return nil }
        let model = modelText(for: role)
        return ResolvedAgent(profileID: profile, model: model.isEmpty ? nil : model, warning: nil)
    }

    /// Shows the hint under each reviewing role that runs on a writer's agent and model, with a suggestion when there is one.
    private func refreshHints() {
        guard suggestReviewers else { return }
        var agents: [String: ResolvedAgent] = [:]
        for id in roleIDs { agents[id] = currentAgent(id) }
        for (id, h) in hints {
            guard let writer = ReviewerHint.clash(reviewer: id, agents: agents, writers: writingRoles), let current = agents[id] else {
                h.row.isHidden = true
                suggestions[id] = nil
                continue
            }
            h.label.stringValue = Self.hintText(writer: writer)
            let suggestion = ReviewerHint.suggestion(for: current, profiles: profiles, verified: verifiedProfiles,
                                                     models: advertisedModels)
            suggestions[id] = suggestion
            if let suggestion {
                h.button.title = suggestion.profileID != current.profileID
                    ? "Use \(profiles.first { $0.id == suggestion.profileID }?.name ?? suggestion.profileID)"
                    : "Use \(suggestion.model ?? Self.agentDefault)"
            }
            h.button.isHidden = suggestion == nil
            h.row.isHidden = false
        }
    }

    /// Sets the row's agent and model to the suggestion, exactly as choosing them by hand does.
    private func useSuggestion(_ role: String) {
        guard let s = suggestions[role], let popup = popups[role],
              let index = profiles.firstIndex(where: { $0.id == s.profileID }) else { return }
        if selectedProfileID(role) != s.profileID {
            popup.selectItem(at: index)
            models[role]?.stringValue = ""
            reloadModels(role)
        }
        models[role]?.stringValue = s.model ?? ""
        updateStart()
    }

    @objc private func useTapped(_ sender: NSButton) {
        guard roleIDs.indices.contains(sender.tag) else { return }
        useSuggestion(roleIDs[sender.tag])
    }

    // MARK: UI

    private func build() {
        root.fill = { $0.panel }
        panel.contentView = root
        observer = RoastAppearanceObserver { [weak self] in self?.refreshRoast() }
        root.roastObserver = observer

        heading.stringValue = "Run \(entry.name)"
        var views: [NSView] = [heading]
        var headingRow: NSView = heading
        if !recipes.isEmpty {
            // The quick start's recipe menu: "Run [quick-fix ▾]".
            heading.stringValue = "Run"
            for r in recipes {
                recipeMenu.addItem(withTitle: r.name)
                recipeMenu.lastItem?.representedObject = r.id
                recipeMenu.lastItem?.toolTip = r.recipe?.description
            }
            recipeMenu.selectItem(at: recipes.firstIndex { $0.id == entry.id } ?? 0)
            recipeMenu.target = self; recipeMenu.action = #selector(recipeChosen(_:))
            recipeMenu.setAccessibilityLabel("Recipe")
            recipeMenu.widthAnchor.constraint(equalToConstant: 220).isActive = true
            let row = NSStackView(views: [heading, recipeMenu])
            row.spacing = 10
            headingRow = row
            views = [row]
        }
        if let d = entry.recipe?.description, !d.isEmpty {
            views.append(WrapLabel(d, font: UI.Font.ui(13), color: RV.secondary))
        }
        if let recipe = entry.recipe, !recipe.steps.isEmpty {
            // What is about to run, as a picture: to look at, not to click. Tall recipes scroll inside it.
            let map = RecipeMapView(frame: NSRect(x: 0, y: 0, width: 640 - 48, height: 100))
            map.isInteractive = false
            map.maxHeight = 220
            map.inset = 2
            map.update(recipe: recipe)
            map.heightAnchor.constraint(equalToConstant: map.intrinsicContentSize.height).isActive = true
            self.map = map
            views.append(map)
        }

        titleField.delegate = self
        titleField.setAccessibilityLabel("Title")
        views.append(labelled("Title", titleBox))

        for (name, input) in (entry.recipe?.inputs ?? [:]).sorted(by: { $0.key < $1.key }) {
            let field = InputField(input, delegate: self, choose: { [weak self] f in self?.chooseFile(for: f) })
            inputFields[name] = field
            views.append(labelled(name.prefix(1).uppercased() + name.dropFirst() + (input.required ? "" : " (optional)"), field.view))
        }

        baseLabel.stringValue = "Starts from \(String(baseCommit.prefix(7)))"
        warning.isHidden = true
        views += [baseLabel, warning]
        if let recipe = entry.recipe, Self.usesTestCommand(recipe) {
            testCommandLabel.stringValue = Self.testCommandLine(testCommand)
            testCommandLabel.toolTip = testCommandLabel.stringValue
            setTestCommandButton.target = self
            setTestCommandButton.action = #selector(setTestCommandTapped)
            setTestCommandButton.isHidden = !testCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let row = NSStackView(views: [testCommandLabel, spacer, setTestCommandButton])
            row.spacing = 8
            testCommandRow = row
            views.append(row)
        }

        if !roleIDs.isEmpty { views.append(roleGrid()) }
        if hasGate {
            specReviewSwitch.toolTip = "Commits the spec at each approval gate and opens a draft pull/merge request for it. " +
                "Its reviews approve the gate or request changes; Finish marks it ready once the code is in."
            views.append(specReviewSwitch)
        }
        fixModePopup.setAccessibilityLabel("Review fixes")
        views.append(labelled("Review fixes", fixModePopup))

        issuesStack.orientation = .vertical
        issuesStack.alignment = .leading
        issuesStack.spacing = 4
        views.append(issuesStack)

        let cancelNative = WorkflowButton(title: "Cancel", style: .secondary, target: nil, action: nil)
        cancelTwin = RoastButtonTwin(native: cancelNative, kind: .text(quiet: false), title: "Cancel", key: "\u{1b}",
                                     target: self, action: #selector(cancelTapped))
        startTwin = RoastButtonTwin(native: startButton, kind: .primary(shortcut: "⌘↩"), title: "Start", key: "\r", modifiers: [.command],
                                    target: self, action: #selector(startTapped))
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [spacer] + cancelTwin.views + startTwin.views)
        buttons.spacing = 8
        buttonRow = buttons

        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(8, after: headingRow)
        stack.setCustomSpacing(8, after: baseLabel)
        // The form scrolls when the sheet is capped to its window; Cancel and Start stay under it.
        stack.translatesAutoresizingMaskIntoConstraints = false
        formStack = stack
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        formScroll.documentView = document
        formScroll.drawsBackground = false
        formScroll.hasVerticalScroller = true
        formScroll.autohidesScrollers = true
        formScroll.borderType = .noBorder
        formScroll.translatesAutoresizingMaskIntoConstraints = false
        buttons.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(formScroll)
        root.addSubview(buttons)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: Self.topInset),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -Self.formGap),
            document.widthAnchor.constraint(equalTo: formScroll.contentView.widthAnchor),
            formScroll.topAnchor.constraint(equalTo: root.topAnchor),
            formScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            formScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            buttons.topAnchor.constraint(equalTo: formScroll.bottomAnchor),
            buttons.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Self.bottomInset),
            root.widthAnchor.constraint(equalToConstant: 640),
        ])
        for v in views where v !== headingRow && v !== baseLabel {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        refreshRoast()
    }

    /// The form kit's field: its label over the control, which takes the sheet's width.
    private func labelled(_ title: String, _ view: NSView) -> NSView {
        let l = lineLabel(title, font: UI.Font.ui(12, .medium), color: RV.secondary)
        let col = NSStackView(views: [l, view])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 6
        view.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        return col
    }

    /// The Roast themes get the heading face and the Roast buttons; the others keep the Workflows buttons.
    private func refreshRoast() {
        let isRoast = IconCatalog.isRoast(for: root)
        startTwin?.apply(isRoast: isRoast)
        cancelTwin?.apply(isRoast: isRoast)
        heading.font = isRoast ? UI.Font.heading(20) : UI.Font.ui(16, .semibold)
        fitToContent()
    }

    private func roleGrid() -> NSGridView {
        let grid = NSGridView(numberOfColumns: 4, rows: 0)
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        grid.addRow(with: [caption("ROLE"), caption("ACCESS"), caption("AGENT"), caption("MODEL")])
        for (i, id) in roleIDs.enumerated() {
            let planned = plannedAgents[id]
            let popup = FieldPopUpButton()
            for p in profiles { popup.addItem(withTitle: p.name); popup.lastItem?.representedObject = p.id }
            if let index = profiles.firstIndex(where: { $0.id == planned?.profileID }) { popup.selectItem(at: index) }
            popup.target = self; popup.action = #selector(profileChanged(_:))
            popup.tag = i
            popups[id] = popup
            let combo = FieldSuggestBox(placeholder: Self.agentDefault, suggestions: [])
            combo.field.delegate = self
            combo.field.setAccessibilityLabel("Model for \(id)")
            combo.onPick = { [weak self] _ in self?.updateStart() }
            combo.widthAnchor.constraint(equalToConstant: 180).isActive = true
            combo.stringValue = planned?.model ?? ""
            models[id] = combo
            reloadModels(id)
            let access = role(id)?.access == .write ? "write" : "read-only"
            grid.addRow(with: [lineLabel(id, font: RV.sans(UI.Font.base, .medium), color: RV.text),
                               lineLabel(access, font: RV.sans(UI.Font.body), color: RV.secondary), popup, combo])
            if suggestReviewers, reviewingRoles.contains(id) {
                let label = lineLabel("", font: RV.sans(UI.Font.body), color: RV.secondary)
                let use = WorkflowButton(title: "", style: .secondary, size: .small, target: self, action: #selector(useTapped(_:)))
                use.tag = i
                let line = NSStackView(views: [label, use])
                line.spacing = 8
                let row = grid.addRow(with: [NSGridCell.emptyContentView, line])
                row.mergeCells(in: NSRange(location: 1, length: 3))
                row.isHidden = true
                hints[id] = (row, label, use)
            }
        }
        grid.column(at: 0).width = 140
        grid.column(at: 1).width = 70
        grid.column(at: 2).width = 170
        for r in 0..<grid.numberOfRows { grid.row(at: r).yPlacement = .center }
        return grid
    }

    private static let topInset: CGFloat = 22, formGap: CGFloat = 22, bottomInset: CGFloat = 20
    private let formScroll = NSScrollView()
    private var formStack: NSStackView?
    private var buttonRow: NSStackView?
    /// The window the sheet is presented on, which caps its height.
    private weak var hostWindow: NSWindow?

    /// The height the whole form needs, buttons included, without scrolling.
    var naturalHeight: CGFloat {
        guard let formStack, let buttonRow else { return 0 }
        root.layoutSubtreeIfNeeded()
        return Self.topInset + formStack.fittingSize.height + Self.formGap + buttonRow.fittingSize.height + Self.bottomInset
    }

    /// The tallest the sheet may be: a little less than the window it is on (a taller sheet runs off the screen and
    /// makes AppKit resize the window behind it), else than the screen.
    private var heightLimit: CGFloat {
        if let w = panel.sheetParent ?? hostWindow { return max(240, w.contentLayoutRect.height - 20) }
        if let screen = NSScreen.main { return max(240, screen.visibleFrame.height - 80) }
        return .greatestFiniteMagnitude
    }

    /// Sizes the sheet to its content, up to `heightLimit` (then the form scrolls), so lines that come and go
    /// (issues, the uncommitted-changes warning) never leave spare height for the role rows to absorb.
    private func fitToContent() {
        let natural = naturalHeight
        guard natural > 0 else { return }
        let height = min(natural, heightLimit)
        guard abs(root.frame.height - height) > 0.5 else { return }
        panel.setContentSize(NSSize(width: 640, height: height))
        root.layoutSubtreeIfNeeded()
    }

    private func caption(_ s: String) -> NSTextField { lineLabel(s, font: RV.sans(UI.Font.caption, .semibold), color: RV.secondary) }

    private func reloadModels(_ role: String) {
        guard let combo = models[role] else { return }
        let ids = selectedProfileID(role).map(advertisedModels) ?? []
        combo.suggestions = [Self.agentDefault] + ids
    }

    /// Refreshes Start and the issues list from a fresh plan.
    private func updateStart() {
        refreshHints()
        let plan = self.plan
        var lines: [(String, NSColor)] = []
        if entry.recipe == nil { lines.append(("✗ " + (entry.error ?? "The recipe could not be loaded"), RV.red)) }
        for issue in plan.issues {
            lines.append(issue.severity == .error ? ("✗ " + issue.message, RV.red) : ("▲ " + issue.message, RV.orange))
        }
        lines += plan.warnings.map { ("▲ " + $0, RV.orange) }
        issuesStack.setViews(lines.map { WrapLabel($0.0, font: RV.sans(UI.Font.body), color: $0.1) }, in: .top)
        for v in issuesStack.arrangedSubviews { v.widthAnchor.constraint(equalTo: issuesStack.widthAnchor).isActive = true }
        issuesStack.isHidden = lines.isEmpty
        fitToContent()
        startTwin.isEnabled = entry.recipe != nil && plan.canStart
        startTwin.visible.needsDisplay = true
    }

    // MARK: Actions

    @objc private func profileChanged(_ sender: NSPopUpButton) {
        let id = roleIDs[sender.tag]
        // Model ids belong to a profile.
        models[id]?.stringValue = ""
        reloadModels(id)
        updateStart()
    }

    private func chooseFile(for field: InputField) {
        let open = NSOpenPanel()
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.allowsMultipleSelection = false
        open.beginSheetModal(for: panel) { [weak self] response in
            guard response == .OK, let url = open.url else { return }
            field.value = url.path
            self?.updateStart()
        }
    }

    @objc private func cancelTapped() { close() }

    @objc private func setTestCommandTapped() { onSetTestCommand?() }

    @objc private func startTapped() {
        guard let r = request else { return }
        let handler = onStart
        close()
        handler?(r)
    }

    public func present(in window: NSWindow) {
        Self.presented.append(self)
        hostWindow = window
        fitToContent()
        window.beginSheet(panel) { [weak self] _ in
            guard let self else { return }
            Self.presented.removeAll { $0 === self }
        }
        let first = inputFields.keys.sorted().first.flatMap { inputFields[$0]?.firstResponder }
        panel.makeFirstResponder(first ?? titleField)
    }

    private func close() { panel.sheetParent?.endSheet(panel) }
}

extension LaunchSheet: NSTextViewDelegate, NSTextFieldDelegate {
    public func textDidChange(_ notification: Notification) { updateStart() }
    public func controlTextDidChange(_ obj: Notification) { updateStart() }
}

/// One input's editor: a multi-line text for `prompt`, a field for `string`, a field and Choose… for `file`.
@MainActor private final class InputField: NSObject {
    let view: NSView
    let firstResponder: NSView
    private let text: NSTextView?
    private let field: NSTextField?
    private let choose: (InputField) -> Void

    var value: String {
        get { text?.string ?? field?.stringValue ?? "" }
        set { if let text { text.string = newValue } else { field?.stringValue = newValue } }
    }

    init(_ input: WorkflowInput, delegate: NSTextViewDelegate & NSTextFieldDelegate, choose: @escaping (InputField) -> Void) {
        self.choose = choose
        let button = WorkflowButton(title: "Choose…", style: .secondary, target: nil, action: nil)
        switch input.kind {
        case .prompt:
            let area = FieldTextArea(editable: true, mono: false, height: 110)
            area.textView.isAutomaticDashSubstitutionEnabled = false
            area.textView.delegate = delegate
            text = area.textView; field = nil; view = area; firstResponder = area.textView
        case .string, .file:
            // A default made from the run's values (`{{run.slug}}`) is known only at launch: say where it comes from.
            let d = input.defaultValue ?? ""
            let box = FieldTextBox(placeholder: TemplateRenderer.references(in: d).isEmpty ? d : "Leave empty to use the run's title")
            box.field.delegate = delegate
            text = nil; field = box.field; firstResponder = box.field
            if input.kind == .file {
                let row = NSStackView(views: [box, button])
                row.orientation = .horizontal
                row.spacing = 8
                view = row
            } else {
                view = box
            }
        }
        super.init()
        button.target = self
        button.action = #selector(chooseTapped)
    }

    @objc private func chooseTapped() { choose(self) }
}
