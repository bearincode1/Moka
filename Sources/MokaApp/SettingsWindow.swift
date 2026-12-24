import AppKit
import SwiftUI
import MokaCore
import MokaAgents
import MokaCodeReview
import MokaTasks
import MokaWorkflows

@MainActor
final class SettingsModel: ObservableObject {
    @Published var settings: AppSettings = AppEnvironment.shared.settings {
        // Agents add verified profiles while this window is open: keep them when an edit here saves the whole settings.
        didSet { AppEnvironment.shared.update { $0 = settings.withVerified($0.verifiedAgentProfiles) } }
    }
    @Published var installed: [String: Bool] = [:]

    func refreshInstalled() {
        var m: [String: Bool] = [:]
        for exe in [settings.phpServer.executable, settings.pythonServer.executable, settings.jsServer.executable, settings.swiftServer.executable, "php", "rg", "git"] {
            m[exe] = Shell.resolveServer(exe) != nil
        }
        installed = m
    }

    // MARK: Agent profiles

    /// Edits the profile list (copy-on-write from the built-ins).
    func updateProfile(_ id: String, _ change: (inout AgentProfile) -> Void) {
        var list = settings.effectiveAgentProfiles
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        change(&list[i])
        settings.agentProfiles = list
    }

    /// Bumped by `resetProfiles` so editors that keep their own text state are recreated.
    @Published var profilesResetGeneration = 0
    func resetProfiles() { settings.agentProfiles = nil; profilesResetGeneration += 1 }

    /// Launches the agent and runs ACP `initialize` (15 s timeout), then stops it. Returns nil on success, else the error.
    nonisolated static func checkProfile(_ p: AgentProfile) async -> String? {
        let scratch = makeScratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let client = ACPClient(profile: p, cwd: scratch)
        do {
            try await client.start()
            client.stop()
            return nil
        } catch {
            client.stop()
            return (error as? JSONRPCError)?.message ?? error.localizedDescription
        }
    }

    /// A scratch directory for a throwaway agent session: the agent must not get the user's home as its working directory.
    nonisolated static func makeScratchDirectory() -> String {
        let path = NSTemporaryDirectory() + "moka-agent-check-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    // MARK: Workflows

    /// Builds Settings › Workflows for the frontmost project; nil when no project window is open.
    var workflowRolesProvider: () -> WorkflowRoleSettingsModel? = { nil }
    @Published var workflowRoles: WorkflowRoleSettingsModel?
    func refreshWorkflowRoles() {
        let roles = workflowRolesProvider()
        roles?.onProjectClosed = { [weak self] in self?.refreshWorkflowRoles() }
        workflowRoles = roles
        let instructions = projectInstructionsProvider()
        instructions?.onProjectClosed = { [weak self] in self?.refreshWorkflowRoles() }
        projectInstructions = instructions
        let level = reviewLevelProvider()
        level?.onProjectClosed = { [weak self] in self?.refreshWorkflowRoles() }
        reviewLevel = level
        let tests = testCommandProvider()
        tests?.onProjectClosed = { [weak self] in self?.refreshWorkflowRoles() }
        testCommand = tests
    }

    /// Builds Settings › Recipes › Tests for the frontmost project; nil when no project window is open.
    var testCommandProvider: () -> TestCommandSettingsModel? = { nil }
    @Published var testCommand: TestCommandSettingsModel?
    /// A category to show, asked for from elsewhere (the launch sheet's Set…); the view takes it and clears it.
    @Published var requestedDestination: SettingsDestination?

    // MARK: Review pickiness

    /// Builds Settings › Review › Pickiness for the frontmost project; nil when no project window is open.
    var reviewLevelProvider: () -> ReviewLevelSettingsModel? = { nil }
    @Published var reviewLevel: ReviewLevelSettingsModel?

    // MARK: Project instructions

    /// Builds Settings › Agents › Project instructions for the frontmost project; nil when no project window is open.
    var projectInstructionsProvider: () -> ProjectInstructionsSettingsModel? = { nil }
    @Published var projectInstructions: ProjectInstructionsSettingsModel?

    func binding(_ p: PluginID) -> Binding<Bool> {
        Binding(get: { self.settings.enabledPlugins.contains(p) },
                set: { on in
                    if on { self.settings.enabledPlugins.insert(p) } else { self.settings.enabledPlugins.remove(p) }
                })
    }
}

/// Colours of a Settings category row.
enum SettingsSidebarStyle {
    static func fill(selected: Bool, hovering: Bool, _ t: ChromeTheme) -> NSColor? { selected ? t.selected : hovering ? t.hover : nil }
    static func text(selected: Bool, _ t: ChromeTheme) -> NSColor { selected ? t.text : t.secondaryText }
}

/// One category in the Settings sidebar: a rounded row in the chrome's own selection colours.
private struct SettingsSidebarRow: View {
    let item: SettingsDestination
    let selected: Bool
    let chrome: ChromeTheme
    let select: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: UI.Space.s) {
                Group {
                    if let folio = item.folioIcon, let img = FolioIcons.image(folio, size: 18) {
                        Image(nsImage: img).renderingMode(.template)
                    } else {
                        Image(systemName: item.symbol)
                    }
                }
                .frame(width: 20)
                .foregroundStyle(Color(nsColor: selected ? chrome.accent : chrome.secondaryText))
                Text(item.rawValue)
                Spacer(minLength: 0)
            }
            .font(Font(UI.Font.ui(14, selected ? .semibold : .regular)))
            .foregroundStyle(Color(nsColor: SettingsSidebarStyle.text(selected: selected, chrome)))
            .padding(.horizontal, UI.Space.s)
            .frame(height: UI.Control.header)
            .background(RoundedRectangle(cornerRadius: UI.Radius.medium)
                .fill(SettingsSidebarStyle.fill(selected: selected, hovering: hovering, chrome).map { Color(nsColor: $0) } ?? .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

enum SettingsDestination: String, CaseIterable {
    case appearance = "Appearance"
    case editor = "Editor"
    case plugins = "Plugins"
    case servers = "Language Servers"
    case agents = "Agents"
    case review = "Review"
    case workflows = "Recipes"
    case tasks = "Tasks & Jira"

    /// The categories listed: Recipes only while its plugin is enabled.
    static func visible(_ settings: AppSettings) -> [SettingsDestination] {
        allCases.filter { $0 != .workflows || settings.isEnabled(.workflows) }
    }

    /// The Folio line icon of the category, where the set has one.
    var folioIcon: String? {
        switch self {
        case .appearance: nil
        case .editor: "doc"
        case .plugins: nil
        case .servers: "terminal"
        case .agents: "agents"
        case .review: "git"
        case .workflows: "recipes"
        case .tasks: "tasks"
        }
    }

    var symbol: String {
        switch self {
        case .appearance: "paintpalette"
        case .editor: "text.cursor"
        case .plugins: "puzzlepiece.extension"
        case .servers: "server.rack"
        case .agents: "person.2"
        case .review: "text.bubble"
        case .workflows: "point.3.connected.trianglepath.dotted"
        case .tasks: "checklist"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var appearance: AppearanceModel
    @State private var destination: SettingsDestination
    @Environment(\.colorScheme) private var scheme

    init(model: SettingsModel, appearance: AppearanceModel, destination: SettingsDestination = .appearance) {
        self.model = model; self.appearance = appearance
        _destination = State(initialValue: destination)
    }

    var body: some View {
        let chrome = ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark)
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: UI.Space.xs) {
                    ForEach(SettingsDestination.visible(model.settings), id: \.self) { item in
                        SettingsSidebarRow(item: item, selected: destination == item, chrome: chrome) { destination = item }
                    }
                }
                .padding(UI.Space.s)
            }
            .accessibilityLabel("Settings categories")
            .frame(width: 216)   // fits "Language Servers" in the app's monospaced face
            .background(Color(nsColor: chrome.panel))
            Rectangle().fill(Color(nsColor: chrome.hairline)).frame(width: 1)
            VStack(alignment: .leading, spacing: 0) {
                Text(destination.rawValue)
                    .font(Font(DialogRoast.headingNSFont(dark: scheme == .dark, size: 20) ?? UI.Font.ui(18, .semibold)))
                    .foregroundStyle(Color(nsColor: chrome.text))
                    .padding(.horizontal, UI.Space.xl)
                    .padding(.top, UI.Space.l)
                    .accessibilityAddTraits(.isHeader)
                Group {
                    switch destination {
                    case .appearance: AppearanceSettingsView(model: appearance)
                    case .editor: editorTab
                    case .plugins: pluginsTab
                    case .servers: serversTab
                    case .agents: AgentsSettingsView(model: model)
                    case .review: ReviewSettingsView(model: model)
                    case .workflows: WorkflowsSettingsView(model: model)
                    case .tasks: TaskManagerSettingsView(model: model)
                    }
                }
                .font(Font(UI.Font.ui(UI.Font.base)))
                .foregroundStyle(Color(nsColor: chrome.text))
                .scrollContentBackground(.hidden)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: chrome.editor))
        }
        .tint(Color(nsColor: chrome.accent))
        .onAppear {
            model.refreshInstalled()
            takeRequestedDestination()
        }
        .onChange(of: model.requestedDestination) { _, _ in takeRequestedDestination() }
        .onChange(of: model.settings.enabledPlugins) { _, _ in
            if !SettingsDestination.visible(model.settings).contains(destination) { destination = .plugins }
        }
    }

    /// Shows the category asked for from elsewhere, once, when it is listed.
    private func takeRequestedDestination() {
        guard let next = model.requestedDestination else { return }
        model.requestedDestination = nil
        if SettingsDestination.visible(model.settings).contains(next) { destination = next }
    }

    private var editorTab: some View {
        SettingsPage {
            TypographySection(model: model)
            SettingsSection("Indentation") {
                SettingsRow("Tab width", controlWidth: 140) {
                    FieldStepper(value: $model.settings.tabWidth, range: 1...8, label: "Tab width")
                }
                SettingsSwitch("Indent with spaces", caption: "A project's .editorconfig goes over both.", isOn: $model.settings.insertSpaces)
            }
            SettingsSection("Keyboard") {
                SettingsRow("Shortcuts", controlWidth: 200) {
                    SettingsChoice(options: Keymap.allCases.map { ($0, $0.title) }, selection: $model.settings.keymap, label: "Shortcuts")
                }
                SettingsSwitch("Vim keys in the editor", caption: "Normal, insert and visual modes, with :w, :q and :s. ⌘ shortcuts stay as they are.",
                               isOn: $model.settings.vimKeys)
            }
            SettingsSection("Editing") {
                SettingsSwitch("Save files automatically", caption: "When switching tabs, windows or apps.", isOn: $model.settings.autoSave)
                SettingsSwitch("Show git blame for the current line", caption: "In the status bar. Needs the Git Blame plugin.",
                               isOn: $model.settings.inlineBlame)
                    .disabled(!model.settings.isEnabled(.gitBlame))
            }
            SettingsSection("Environment") {
                SettingsRow("Terminal shell") { FieldText("Terminal shell", text: $model.settings.terminalShell) }
                SettingsRow("Excluded folders", caption: "Comma separated") {
                    FieldText("Excluded folders", text: Binding(
                        get: { model.settings.excludedFolders.joined(separator: ", ") },
                        set: { model.settings.excludedFolders = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }),
                              commitsOnEnd: true)
                }
            }
        }
    }

    private var pluginsTab: some View {
        SettingsPage {
            SettingsSection("Built-in plugins") {
                ForEach(PluginID.allCases) { p in
                    HStack(alignment: .center, spacing: UI.Space.l) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.title).font(Font(UI.Font.ui(UI.Font.base, .medium)))
                            Text(p.summary).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.secondaryText))
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Cost: \(p.cost)").font(Font(UI.Font.ui(10))).foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: UI.Space.s)
                        Toggle(p.title, isOn: model.binding(p)).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                }
            }
        }
    }

    private var serversTab: some View {
        SettingsPage {
            SettingsSection("PHP") {
                SettingsRow("Server") {
                    SettingsChoice(options: [(LanguageServerCommand.intelephense, "Intelephense"), (LanguageServerCommand.phpactor, "Phpactor")],
                                   selection: $model.settings.phpServer, label: "PHP server")
                }
                status(model.settings.phpServer.executable,
                       install: model.settings.phpServer == .intelephense ? "npm install -g intelephense" : "composer global require phpactor/phpactor")
                SettingsRow("Intelephense license key", caption: "Optional, enables premium features.") {
                    FieldText("Licence key", text: Binding(
                        get: { model.settings.intelephenseLicenceKey ?? "" },
                        set: { model.settings.intelephenseLicenceKey = $0.isEmpty ? nil : $0 }),
                              label: "Intelephense license key", secure: true)
                }
                status("php", install: "brew install php")
            }
            SettingsSection("Python") {
                SettingsRow("Server") {
                    SettingsChoice(options: [(LanguageServerCommand.pyright, "Pyright"), (LanguageServerCommand.pylsp, "python-lsp-server")],
                                   selection: $model.settings.pythonServer, label: "Python server")
                }
                status(model.settings.pythonServer.executable,
                       install: model.settings.pythonServer == .pyright ? "npm install -g pyright" : "pip3 install python-lsp-server")
            }
            SettingsSection("JavaScript / TypeScript") {
                status(model.settings.jsServer.executable, install: "npm install -g typescript typescript-language-server")
            }
            SettingsSection("Swift") {
                status(model.settings.swiftServer.executable, install: "xcode-select --install")
            }
            SettingsSection("Tools") {
                status("rg", install: "brew install ripgrep")
            }
        }
    }

    @ViewBuilder
    private func status(_ exe: String, install: String) -> some View {
        HStack(spacing: UI.Space.s) {
            Image(systemName: model.installed[exe] == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(model.installed[exe] == true ? Color(nsColor: UI.Status.success) : Color(nsColor: UI.Status.warning))
            Text(exe).font(Font(UI.Font.monoUI(UI.Font.base)))
                .fixedSize(horizontal: false, vertical: true)
            if model.installed[exe] != true {
                Spacer(minLength: UI.Space.s)
                Text(install).font(Font(UI.Font.monoUI(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.secondaryText)).textSelection(.enabled)
                KitButton("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(install, forType: .string)
                }
            } else {
                Text("installed").font(Font(UI.Font.ui(UI.Font.body))).foregroundStyle(Color(nsColor: UI.secondaryText))
                Spacer(minLength: 0)
            }
        }
        .frame(minHeight: 30)
    }
}

/// Text <-> profile fields. One argument / one `KEY=value` per line, so values may contain spaces and commas.
enum ProfileText {
    static func formatArgs(_ a: [String]) -> String { a.joined(separator: "\n") }
    static func parseArgs(_ s: String) -> [String] {
        s.split(separator: "\n", omittingEmptySubsequences: true).map { $0.hasSuffix("\r") ? String($0.dropLast()) : String($0) }.filter { !$0.isEmpty }
    }
    static func formatEnv(_ e: [String: String]) -> String { e.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n") }
    static func parseEnv(_ s: String) -> [String: String] {
        var env: [String: String] = [:]
        for line in s.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { env[key] = String(line[line.index(after: eq)...]).trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
        }
        return env
    }
}

/// Multi-line monospaced editor that keeps its own text while typing (parsing is lossy, so it must not round-trip).
struct LinesEditor: View {
    let title: String
    let onChange: (String) -> Void
    @State private var text: String
    init(title: String, initial: String, onChange: @escaping (String) -> Void) {
        self.title = title; self.onChange = onChange; _text = State(initialValue: initial)
    }
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let chrome = ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark)
        let box = RoundedRectangle(cornerRadius: FieldStyle.radius, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Font(UI.Font.ui(12, .medium))).foregroundStyle(Color(nsColor: chrome.secondaryText))
            TextEditor(text: $text)
                .font(Font(UI.Font.monoUI(UI.Font.base)))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 6).padding(.vertical, 6)
                .frame(height: 62)
                .background(box.fill(Color(nsColor: chrome.inputFill)))
                .overlay(box.stroke(Color(nsColor: chrome.inputRim), lineWidth: 1))
                .onChange(of: text) { _, v in onChange(v) }
        }
    }
}

/// Settings › Agents: defaults, behaviour and the editable agent profiles.
struct AgentsSettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var checking: Set<String> = []
    @State private var results: [String: String] = [:]

    var body: some View {
        SettingsPage {
            SettingsSection("Defaults") {
                SettingsRow("Default agent") {
                    SettingsChoice(options: model.settings.effectiveAgentProfiles.map { ($0.id, $0.name) },
                                   selection: $model.settings.defaultAgentProfileID, label: "Default agent")
                }
                SettingsRow("Agents at once", caption: "The most agents that run at the same time.", controlWidth: 140) {
                    FieldStepper(value: $model.settings.maxConcurrentAgents, range: 1...32, label: "Agents at once")
                }
                SettingsSwitch("Give agents Moka's search and checks",
                               caption: "Tools to find PHP symbols and to check the files they change with php -l, PHPStan, Psalm and ESLint. For sessions connected from now on.",
                               isOn: $model.settings.agentTools)
                SettingsSwitch("Notify about agent sessions and recipe runs", isOn: $model.settings.agentNotifications)
                SettingsSwitch("Resume interrupted sessions when a project opens", isOn: $model.settings.resumeAgentsOnOpen)
                SettingsRow("Default finish action") {
                    SettingsChoice(options: [("mr", "Open pull request"), ("merge", "Merge locally")],
                                   selection: $model.settings.defaultFinishAction, label: "Default finish action")
                }
            }
            ProjectInstructionsSection(model: model.projectInstructions)
            SettingsSection("Agent profiles") {
                ForEach(model.settings.effectiveAgentProfiles) { p in
                    profileEditor(p)
                }
                KitButton("Reset to Built-in Profiles") { model.resetProfiles() }
                    .disabled(model.settings.agentProfiles == nil)
            }
        }
    }

    @ViewBuilder
    private func profileEditor(_ p: AgentProfile) -> some View {
        SettingsCard {
            HStack(alignment: .top, spacing: UI.Space.m) {
                KitField("Name") {
                    FieldText("Name", text: Binding(get: { p.name }, set: { v in model.updateProfile(p.id) { $0.name = v } }),
                              label: "\(p.name) name")
                }
                KitField("Command") {
                    FieldText("Command", text: Binding(get: { p.command }, set: { v in model.updateProfile(p.id) { $0.command = v } }),
                              label: "\(p.name) command")
                }
            }
            HStack(alignment: .top, spacing: UI.Space.m) {
                LinesEditor(title: "Arguments (one per line)", initial: ProfileText.formatArgs(p.args)) { v in
                    model.updateProfile(p.id) { $0.args = ProfileText.parseArgs(v) }
                }
                .id("\(p.id)-args-\(model.profilesResetGeneration)")
                LinesEditor(title: "Environment (one KEY=value per line)", initial: ProfileText.formatEnv(p.env)) { v in
                    model.updateProfile(p.id) { $0.env = ProfileText.parseEnv(v) }
                }
                .id("\(p.id)-env-\(model.profilesResetGeneration)")
            }
            HStack(alignment: .top, spacing: UI.Space.m) {
                LinesEditor(title: "Reads natively (one file per line)",
                            initial: p.effectiveNativeInstructions.files.joined(separator: "\n")) { v in
                    model.updateProfile(p.id) { $0.nativeInstructions = Self.native($0, files: v, fallback: nil) }
                }
                .id("\(p.id)-native-\(model.profilesResetGeneration)")
                LinesEditor(title: "…only when none of those exist",
                            initial: p.effectiveNativeInstructions.fallback.joined(separator: "\n")) { v in
                    model.updateProfile(p.id) { $0.nativeInstructions = Self.native($0, files: nil, fallback: v) }
                }
                .id("\(p.id)-native-fallback-\(model.profilesResetGeneration)")
            }
            HStack(spacing: UI.Space.s) {
                KitButton(checking.contains(p.id) ? "Checking…" : "Check") { check(p) }
                    .disabled(checking.contains(p.id))
                if let r = results[p.id] {
                    Image(systemName: r == "OK" ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(r == "OK" ? Color(nsColor: UI.Status.success) : Color(nsColor: UI.Status.danger))
                    Text(r).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.secondaryText)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
    }

    /// The profile's native list with one side replaced by the editor's lines (blank lines dropped).
    static func native(_ p: AgentProfile, files: String?, fallback: String?) -> NativeInstructions {
        let lines = { (t: String) in t.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty } }
        var n = p.effectiveNativeInstructions
        if let files { n.files = lines(files) }
        if let fallback { n.fallback = lines(fallback) }
        return n
    }

    private func check(_ p: AgentProfile) {
        checking.insert(p.id)
        results[p.id] = nil
        Task {
            let err = await SettingsModel.checkProfile(p)
            results[p.id] = err ?? "OK"
            if err == nil { model.settings.verifiedAgentProfiles.insert(p.id) }
            checking.remove(p.id)
        }
    }
}

/// Settings › Review: which agent and model run AI reviews, the project's pickiness, and the guidelines sent with
/// every review.
struct ReviewSettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var models: [String] = []
    @State private var loadingModels = false

    private var reviewModel: Binding<String> {
        Binding(get: { model.settings.reviewModel ?? "" },
                set: { model.settings.reviewModel = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 })
    }

    /// What the model picker offers: the advertised models, plus the configured one when the agent no longer advertises it.
    private var offered: [String] {
        let current = model.settings.reviewModel ?? ""
        return models.contains(current) || current.isEmpty ? models : models + [current]
    }

    private var advertised: [String] {
        model.settings.reviewAgentProfile.map { AgentModelCatalog.advertised(profileID: $0.id).map(\.value) } ?? []
    }

    var body: some View {
        SettingsPage {
            SettingsSection("AI review") {
                SettingsRow("Review agent") {
                    SettingsChoice(options: [("", "Default agent")] + model.settings.effectiveAgentProfiles.map { ($0.id, $0.name) },
                                   selection: Binding(get: { model.settings.reviewAgentProfileID ?? "" },
                                                      set: { model.settings.reviewAgentProfileID = $0.isEmpty ? nil : $0 }),
                                   label: "Review agent")
                }
                SettingsRow("Default model") {
                    FieldText("Agent default", text: reviewModel, label: "Default model", commitsOnEnd: true)
                }
                if !offered.isEmpty {
                    SettingsRow("Model", caption: "The models the review agent offers.") {
                        SettingsChoice(options: [("", "Agent default")] + offered.map { ($0, $0) }, selection: reviewModel, label: "Model")
                    }
                }
                HStack(spacing: UI.Space.s) {
                    KitButton(loadingModels ? "Loading Models…" : "Load Models from Agent") { loadModels() }
                        .disabled(loadingModels)
                    SettingsNote("Asks the review agent which models it offers.")
                }
                SettingsNote("A review runs the agent read-only in a temporary worktree of the request's head revision. It reads the repository through Moka's review tools and runs no builds or tests: CI's results are part of its brief. Nothing is posted unless you post it. The default model is preselected when a review starts; pick another one there to use it for that review only. A model the agent does not advertise is ignored.")
            }
            ReviewLevelSection(model: model.reviewLevel)
            SettingsSection("Self-hosted GitLab") {
                SettingsRow("GitLab host") {
                    FieldText("gitlab.example.com", text: $model.settings.gitlabHost, label: "GitLab host")
                }
                SettingsNote("Set this when the repository's origin is a self-hosted GitLab. It is passed to glab as GITLAB_HOST; sign in first with: glab auth login --hostname <host>. Leave empty to detect it from the remote.")
            }
            SettingsSection("Review guidelines") {
                Text(ReviewGuidelines.fileURL.path)
                    .fixedSize(horizontal: false, vertical: true)
                    .font(Font(UI.Font.monoUI(UI.Font.caption)))
                    .textSelection(.enabled)
                HStack(spacing: UI.Space.s) {
                    KitButton("Open in Editor") { NSWorkspace.shared.open(ReviewGuidelines.fileURL) }
                    KitButton("Reset to Default") {
                        try? ReviewGuidelines.resetToDefault()
                        NSWorkspace.shared.activateFileViewerSelecting([ReviewGuidelines.fileURL])
                    }
                }
                SettingsNote("Sent with every review prompt. Edit it to change what the reviewer flags and how it writes.")
            }
        }
        .onAppear { _ = ReviewGuidelines.load(); models = advertised; model.refreshWorkflowRoles() }
        .onChange(of: model.settings.reviewAgentProfileID) { _, _ in models = advertised }
    }

    private func loadModels() {
        guard let profile = model.settings.reviewAgentProfile else { return }
        loadingModels = true
        Task {
            let scratch = SettingsModel.makeScratchDirectory()
            defer { try? FileManager.default.removeItem(atPath: scratch) }
            models = await AgentModelCatalog.discover(profile: profile, cwd: scratch).map(\.value)
            loadingModels = false
        }
    }
}

/// Settings › Workflows: which agent runs each workflow role in one project, as `ProjectSettings.workflowRoleAgents`
/// (role id → profile and model). "Default" (no key) leaves the role to its role file or the default agent.
@MainActor
final class WorkflowRoleSettingsModel: ObservableObject {
    struct ProfileOption: Equatable {
        let id: String
        let name: String
    }

    /// What a saver throws when its project window has closed: the edit has nowhere to go.
    struct ProjectClosed: Error {}

    let projectName: String
    /// `<project>/.moka/project.json`, named in a save error.
    let settingsFile: String
    let roles: [WorkflowRole]
    private let profiles: [AgentProfile]
    private let advertisedModels: (String) -> [String]
    private let save: ([String: FlowStageChoice]) throws -> Void
    /// The saved choices: an edit that could not be saved is not kept.
    @Published private(set) var choices: [String: FlowStageChoice]
    /// Why the last edit was not saved; cleared by the next successful save.
    @Published private(set) var saveError: String?
    /// Set once a save finds the project window closed; the owner then shows another project or none.
    @Published private(set) var projectClosed = false
    var onProjectClosed: (() -> Void)?

    init(projectName: String, settingsFile: String, roles: [WorkflowRole], profiles: [AgentProfile],
         choices: [String: FlowStageChoice], advertisedModels: @escaping (String) -> [String],
         save: @escaping ([String: FlowStageChoice]) throws -> Void) {
        self.projectName = projectName
        self.settingsFile = settingsFile
        self.roles = roles.sorted { $0.id < $1.id }
        self.profiles = profiles
        self.choices = choices
        self.advertisedModels = advertisedModels
        self.save = save
    }

    func label(_ role: WorkflowRole) -> String { "\(role.name) · \(role.access == .write ? "write" : "read-only")" }

    /// The chosen profile id; "" for Default.
    func profileID(_ role: String) -> String { choices[role]?.profileID ?? "" }

    /// The chosen model; "" for the agent's default.
    func model(_ role: String) -> String { choices[role]?.model ?? "" }

    /// Default, the installed profiles, and the chosen profile when this machine does not have it (project settings
    /// are shared through git; profiles are per machine).
    func profileOptions(_ role: String) -> [ProfileOption] {
        var options = [ProfileOption(id: "", name: "Default")] + profiles.map { ProfileOption(id: $0.id, name: $0.name) }
        let chosen = profileID(role)
        if !chosen.isEmpty, !profiles.contains(where: { $0.id == chosen }) {
            options.append(ProfileOption(id: chosen, name: "\(chosen) (not installed)"))
        }
        return options
    }

    /// The models the chosen profile's agent advertised; none for Default.
    func models(for role: String) -> [String] {
        let profile = profileID(role)
        return profile.isEmpty ? [] : advertisedModels(profile)
    }

    /// "" removes the role's key. A model belongs to its profile, so changing the profile clears it.
    func setProfile(_ profileID: String, for role: String) {
        var next = choices
        if profileID.isEmpty {
            next[role] = nil
        } else if choices[role]?.profileID != profileID {
            next[role] = FlowStageChoice(profileID: profileID)
        }
        commit(next)
    }

    /// Ignored for Default, which has no model; an empty model is the agent's default.
    func setModel(_ model: String, for role: String) {
        guard var choice = choices[role] else { return }
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        choice.model = trimmed.isEmpty ? nil : trimmed
        var next = choices
        next[role] = choice
        commit(next)
    }

    private func commit(_ next: [String: FlowStageChoice]) {
        guard next != choices, !projectClosed else { return }
        do {
            try save(next)
            choices = next
            saveError = nil
        } catch is ProjectClosed {
            projectClosed = true
            onProjectClosed?()
        } catch {
            saveError = "Couldn't save to \(settingsFile): \(error.localizedDescription)"
        }
    }
}

/// Settings › Workflows: a row per role of the frontmost project (name and access, profile popup, model combo).
struct WorkflowsSettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        SettingsPage {
            SettingsSection("Launching") {
                SettingsSwitch("Suggest a different model for reviewers",
                               caption: "Applies to you, in every project. When a role that reviews runs on the same agent and model as a "
                                   + "role that writes, the launch sheet says so and offers another agent or model.",
                               isOn: $model.settings.suggestReviewerModel)
            }
            TestCommandSection(model: model.testCommand)
            if let roles = model.workflowRoles {
                WorkflowRoleRows(roles: roles)
            } else {
                SettingsSection("Role agents") {
                    SettingsNote("Open a project to choose which agent runs each recipe role.")
                }
            }
        }
        .onAppear { model.refreshWorkflowRoles() }
    }
}

private struct WorkflowRoleRows: View {
    @ObservedObject var roles: WorkflowRoleSettingsModel

    var body: some View {
        SettingsSection("Role agents · \(roles.projectName)") {
            ForEach(roles.roles, id: \.id) { role in
                SettingsRow(roles.label(role), controlWidth: nil) {
                    HStack(spacing: UI.Space.s) {
                        SettingsChoice(options: roles.profileOptions(role.id).map { ($0.id, $0.name) },
                                       selection: Binding(get: { roles.profileID(role.id) }, set: { roles.setProfile($0, for: role.id) }),
                                       label: "\(role.name) profile")
                            .frame(width: 170)
                        modelCombo(role)
                    }
                }
            }
            if let error = roles.saveError {
                SettingsNote(error, color: UI.Status.danger)
            }
            SettingsNote("Saved in this project's .moka/project.json. A step's own profile or model wins over this table; Default uses the role file's agent, else the default agent. A profile this machine does not have is skipped at launch.")
        }
    }

    /// A model field with a menu of the profile's advertised models; disabled for Default.
    private func modelCombo(_ role: WorkflowRole) -> some View {
        let isDefault = roles.profileID(role.id).isEmpty
        let offered = roles.models(for: role.id)
        return HStack(spacing: 2) {
            // Saved (and trimmed) once, on Return or when the field loses focus, not on every keystroke.
            FieldText("Agent default", text: Binding(get: { roles.model(role.id) }, set: { roles.setModel($0, for: role.id) }),
                      label: "\(role.name) model", commitsOnEnd: true)
            Menu {
                Button("Agent default") { roles.setModel("", for: role.id) }
                ForEach(offered, id: \.self) { m in Button(m) { roles.setModel(m, for: role.id) } }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(offered.isEmpty)
        }
        .frame(width: 200)
        .disabled(isDefault)
        .opacity(isDefault ? 0.5 : 1)
    }
}

@MainActor
final class SettingsWindowController: NSWindowController {
    private let model = SettingsModel()
    private lazy var appearance = AppearanceModel.live(settings: model)
    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 560),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "Moka Settings"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.contentViewController = NSHostingController(rootView: SettingsView(model: model, appearance: appearance))
        w.contentMinSize = NSSize(width: 720, height: 480)
        w.setContentSize(NSSize(width: 800, height: 560))
        w.center()
        model.workflowRolesProvider = { ProjectWindowController.frontmost?.workflowRoleSettings() }
        model.projectInstructionsProvider = { ProjectWindowController.frontmost?.projectInstructionsSettings() }
        model.reviewLevelProvider = { ProjectWindowController.frontmost?.reviewLevelSettings() }
        model.testCommandProvider = { ProjectWindowController.frontmost?.testCommandSettings() }
        // Settings › Workflows follows the project window that was in front when Settings came forward.
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.refreshWorkflowRoles() }
        })
        // Another project window came to the front, or one closed (refreshed once it is gone from the window list).
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil,
                                                                queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.projectWindowChanged(note) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil,
                                                                queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.projectWindowChanged(note) }
        })
    }
    required init?(coder: NSCoder) { fatalError() }

    private var observers: [NSObjectProtocol] = []

    private func projectWindowChanged(_ note: Notification) {
        guard (note.object as? NSWindow)?.windowController is ProjectWindowController else { return }
        DispatchQueue.main.async { [weak self] in self?.model.refreshWorkflowRoles() }
    }

    /// Shows Settings at `destination`.
    func show(_ destination: SettingsDestination) {
        model.requestedDestination = destination
        showWindow(nil)
    }

    override func showWindow(_ sender: Any?) {
        model.refreshInstalled()
        model.refreshWorkflowRoles()
        super.showWindow(sender)
    }
}
