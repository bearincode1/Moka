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
    }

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
                Image(systemName: item.symbol).frame(width: 20)
                Text(item.rawValue)
                Spacer(minLength: 0)
            }
            .font(Font(UI.Font.base(selected ? .semibold : .regular)))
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
    case workflows = "Workflows"
    case tasks = "Tasks & Jira"

    /// The categories listed: Workflows only while its plugin is enabled.
    static func visible(_ settings: AppSettings) -> [SettingsDestination] {
        allCases.filter { $0 != .workflows || settings.isEnabled(.workflows) }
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
            .frame(width: 188)
            .background(Color(nsColor: chrome.panel))
            Rectangle().fill(Color(nsColor: chrome.border)).frame(width: 1)
            VStack(alignment: .leading, spacing: 0) {
                Text(destination.rawValue)
                    .font(Font(DialogRoast.headingNSFont(dark: scheme == .dark, size: 22) ?? UI.Font.ui(18, .semibold)))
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
        .onAppear { model.refreshInstalled() }
        .onChange(of: model.settings.enabledPlugins) { _, _ in
            if !SettingsDestination.visible(model.settings).contains(destination) { destination = .plugins }
        }
    }

    private var editorTab: some View {
        Form {
            Section("Typography") {
                TextField("Font (PostScript name)", text: $model.settings.fontName)
                Stepper("Font size: \(Int(model.settings.fontSize))", value: $model.settings.fontSize, in: 8...32)
            }
            Section("Indentation") {
                Stepper("Tab width: \(model.settings.tabWidth)", value: $model.settings.tabWidth, in: 1...8)
                Toggle("Indent with spaces", isOn: $model.settings.insertSpaces)
            }
            Section("Editing") {
                Toggle("Save files automatically (when switching tabs, windows or apps)", isOn: $model.settings.autoSave)
                Toggle("Show git blame for the current line in the status bar", isOn: $model.settings.inlineBlame)
                    .disabled(!model.settings.isEnabled(.gitBlame))
            }
            Section("Environment") {
                TextField("Terminal shell", text: $model.settings.terminalShell)
                TextField("Excluded folders (comma separated)", text: Binding(
                    get: { model.settings.excludedFolders.joined(separator: ", ") },
                    set: { model.settings.excludedFolders = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }))
            }
        }
        .formStyle(.grouped)
    }

    private var pluginsTab: some View {
        Form {
            Section("Built-in plugins") {
                ForEach(PluginID.allCases) { p in
                    Toggle(isOn: model.binding(p)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.title).font(Font(UI.Font.ui(UI.Font.base, .medium)))
                            Text(p.summary).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary)
                            Text("Cost: \(p.cost)").font(Font(UI.Font.ui(10))).foregroundStyle(.tertiary)
                        }
                    }
                    .toggleStyle(.switch)
                    .padding(.vertical, UI.Space.xs)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var serversTab: some View {
        Form {
            Section("PHP") {
                Picker("Server", selection: $model.settings.phpServer) {
                    Text("Intelephense").tag(LanguageServerCommand.intelephense)
                    Text("Phpactor").tag(LanguageServerCommand.phpactor)
                }
                status(model.settings.phpServer.executable,
                       install: model.settings.phpServer == .intelephense ? "npm install -g intelephense" : "composer global require phpactor/phpactor")
                SecureField("Intelephense licence key (optional, enables premium features)", text: Binding(
                    get: { model.settings.intelephenseLicenceKey ?? "" },
                    set: { model.settings.intelephenseLicenceKey = $0.isEmpty ? nil : $0 }))
                status("php", install: "brew install php")
            }
            Section("Python") {
                Picker("Server", selection: $model.settings.pythonServer) {
                    Text("Pyright").tag(LanguageServerCommand.pyright)
                    Text("python-lsp-server").tag(LanguageServerCommand.pylsp)
                }
                status(model.settings.pythonServer.executable,
                       install: model.settings.pythonServer == .pyright ? "npm install -g pyright" : "pip3 install python-lsp-server")
            }
            Section("JavaScript / TypeScript") {
                status(model.settings.jsServer.executable, install: "npm install -g typescript typescript-language-server")
            }
            Section("Swift") {
                status(model.settings.swiftServer.executable, install: "xcode-select --install")
            }
            Section("Tools") {
                status("rg", install: "brew install ripgrep")
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func status(_ exe: String, install: String) -> some View {
        HStack {
            Image(systemName: model.installed[exe] == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(model.installed[exe] == true ? Color(nsColor: UI.Status.success) : Color(nsColor: UI.Status.warning))
            Text(exe).font(.system(.body, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
            if model.installed[exe] != true {
                Spacer(minLength: UI.Space.s)
                Text(install).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(install, forType: .string)
                }
            } else {
                Text("installed").foregroundStyle(.secondary)
            }
        }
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
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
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
        Form {
            Section("Defaults") {
                Picker("Default agent", selection: $model.settings.defaultAgentProfileID) {
                    ForEach(model.settings.effectiveAgentProfiles) { Text($0.name).tag($0.id) }
                }
                Stepper("Run at most \(model.settings.maxConcurrentAgents) agents at once", value: $model.settings.maxConcurrentAgents, in: 1...32)
                Toggle("Notify about agent sessions, Flows and Workflows", isOn: $model.settings.agentNotifications)
                Toggle("Resume interrupted sessions when a project opens", isOn: $model.settings.resumeAgentsOnOpen)
                Picker("Default finish action", selection: $model.settings.defaultFinishAction) {
                    Text("Open merge request").tag("mr")
                    Text("Merge locally").tag("merge")
                }
            }
            ProjectInstructionsSection(model: model.projectInstructions)
            Section("Agent profiles") {
                ForEach(model.settings.effectiveAgentProfiles) { p in
                    profileEditor(p)
                }
                Button("Reset to built-in profiles") { model.resetProfiles() }
                    .disabled(model.settings.agentProfiles == nil)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func profileEditor(_ p: AgentProfile) -> some View {
        VStack(alignment: .leading, spacing: UI.Space.s) {
            TextField("Name", text: Binding(get: { p.name }, set: { v in model.updateProfile(p.id) { $0.name = v } }))
                .font(Font(UI.Font.ui(UI.Font.base, .semibold)))
            TextField("Command", text: Binding(get: { p.command }, set: { v in model.updateProfile(p.id) { $0.command = v } }))
                .font(.system(.body, design: .monospaced))
            LinesEditor(title: "Arguments (one per line)", initial: ProfileText.formatArgs(p.args)) { v in
                model.updateProfile(p.id) { $0.args = ProfileText.parseArgs(v) }
            }
            .id("\(p.id)-args-\(model.profilesResetGeneration)")
            LinesEditor(title: "Environment (one KEY=value per line)", initial: ProfileText.formatEnv(p.env)) { v in
                model.updateProfile(p.id) { $0.env = ProfileText.parseEnv(v) }
            }
            .id("\(p.id)-env-\(model.profilesResetGeneration)")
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
            HStack {
                Button(checking.contains(p.id) ? "Checking…" : "Check") { check(p) }
                    .disabled(checking.contains(p.id))
                if let r = results[p.id] {
                    Image(systemName: r == "OK" ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(r == "OK" ? Color(nsColor: UI.Status.success) : Color(nsColor: UI.Status.danger))
                    Text(r).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
        .padding(.vertical, UI.Space.xs)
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
        Form {
            Section("AI review") {
                Picker("Review agent", selection: Binding(
                    get: { model.settings.reviewAgentProfileID ?? "" },
                    set: { model.settings.reviewAgentProfileID = $0.isEmpty ? nil : $0 })) {
                    Text("Default agent").tag("")
                    ForEach(model.settings.effectiveAgentProfiles) { Text($0.name).tag($0.id) }
                }
                TextField("Default model", text: reviewModel, prompt: Text("Agent default"))
                    .autocorrectionDisabled()
                HStack(spacing: UI.Space.s) {
                    Button(loadingModels ? "Loading Models…" : "Load Models from Agent") { loadModels() }
                        .disabled(loadingModels)
                    Text("Asks the review agent which models it offers.")
                        .font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary)
                }
                if !offered.isEmpty {
                    Picker("Model", selection: reviewModel) {
                        Text("Agent default").tag("")
                        ForEach(offered, id: \.self) { Text($0).tag($0) }
                    }
                }
                Text("A review runs the agent read-only in a temporary worktree of the request's head revision. It reads the repository through Moka's review tools and runs no builds or tests: CI's results are part of its brief. Nothing is posted unless you post it. The default model is preselected when a review starts; pick another one there to use it for that review only. A model the agent does not advertise is ignored.")
                    .font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary)
            }
            ReviewLevelSection(model: model.reviewLevel)
            Section("Self-hosted GitLab") {
                TextField("GitLab host", text: $model.settings.gitlabHost, prompt: Text("gitlab.example.com"))
                    .autocorrectionDisabled()
                Text("Set this when the repository's origin is a self-hosted GitLab. It is passed to glab as GITLAB_HOST; sign in first with: glab auth login --hostname <host>. Leave empty to detect it from the remote.")
                    .font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary)
            }
            Section("Review guidelines") {
                Text(ReviewGuidelines.fileURL.path)
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                HStack(spacing: UI.Space.s) {
                    Button("Open in Editor") { NSWorkspace.shared.open(ReviewGuidelines.fileURL) }
                    Button("Reset to Default") {
                        try? ReviewGuidelines.resetToDefault()
                        NSWorkspace.shared.activateFileViewerSelecting([ReviewGuidelines.fileURL])
                    }
                }
                Text("Sent with every review prompt. Edit it to change what the reviewer flags and how it writes.")
                    .font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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
        Form {
            Section("Launching") {
                Toggle("Suggest a different model for reviewers", isOn: $model.settings.suggestReviewerModel)
                Text("Applies to you, in every project. When a role that reviews runs on the same agent and model as a "
                     + "role that writes, the launch sheet says so and offers another agent or model.")
                    .font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let roles = model.workflowRoles {
                WorkflowRoleRows(roles: roles)
            } else {
                Section("Role agents") {
                    Text("Open a project to choose which agent runs each workflow role.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshWorkflowRoles() }
    }
}

private struct WorkflowRoleRows: View {
    @ObservedObject var roles: WorkflowRoleSettingsModel

    var body: some View {
        Section("Role agents · \(roles.projectName)") {
            ForEach(roles.roles, id: \.id) { role in
                LabeledContent {
                    HStack(spacing: UI.Space.s) {
                        Picker("Profile", selection: Binding(get: { roles.profileID(role.id) },
                                                             set: { roles.setProfile($0, for: role.id) })) {
                            ForEach(roles.profileOptions(role.id), id: \.id) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden()
                        .frame(width: 170)
                        modelCombo(role.id)
                    }
                } label: {
                    Text(roles.label(role))
                }
            }
            if let error = roles.saveError {
                Text(error).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.Status.danger)).textSelection(.enabled)
            }
            Text("Saved in this project's .moka/project.json. A step's own profile or model wins over this table; Default uses the role file's agent, else the default agent. A profile this machine does not have is skipped at launch.")
                .font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary)
        }
    }

    /// A model field with a menu of the profile's advertised models; disabled for Default.
    private func modelCombo(_ role: String) -> some View {
        let isDefault = roles.profileID(role).isEmpty
        let offered = roles.models(for: role)
        return HStack(spacing: 2) {
            WorkflowModelField(saved: roles.model(role)) { roles.setModel($0, for: role) }
            Menu {
                Button("Agent default") { roles.setModel("", for: role) }
                ForEach(offered, id: \.self) { m in Button(m) { roles.setModel(m, for: role) } }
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
    }
}

/// A role's model, edited as a draft: saved (and trimmed) once, on Return or when the field loses focus, not on every
/// keystroke. Follows the saved model while not being edited (the menu, another profile).
private struct WorkflowModelField: View {
    let saved: String
    let commit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Model", text: $draft, prompt: Text("Agent default"))
            .labelsHidden()
            .autocorrectionDisabled()
            .focused($focused)
            .onSubmit { commit(draft) }
            .onChange(of: focused) { _, isFocused in if !isFocused { commit(draft) } }
            .onChange(of: saved) { _, value in if !focused { draft = value } }
            .onAppear { draft = saved }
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

    override func showWindow(_ sender: Any?) {
        model.refreshInstalled()
        model.refreshWorkflowRoles()
        super.showWindow(sender)
    }
}
