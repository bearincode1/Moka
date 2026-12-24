import Foundation

/// Built-in plugins. Everything that costs CPU/memory beyond plain editing can be switched off.
public enum PluginID: String, Codable, CaseIterable, Sendable, Identifiable {
    case phpIntelligence        // PHP language server (Intelephense / Phpactor)
    case pythonIntelligence     // Python language server (Pyright / pylsp)
    case jsIntelligence         // typescript-language-server
    case swiftIntelligence      // sourcekit-lsp
    case symbolIndex            // Moka's own PHP symbol index (Go to Symbol, shared across worktrees)
    case frameworkNavigation    // Laravel / Symfony awareness (routes, config, services, templates)
    case diagnostics            // Errors/warnings while typing
    case gitIntegration         // Branch status, worktrees, gutter changes
    case staticAnalysis         // PHPStan / Psalm / ESLint on save (the project's own tools)
    case agents                 // Parallel AI agent sessions (ACP), each in its own worktree
    case codeReview             // Review tab for GitHub/GitLab requests, with an optional AI review
    case taskManager            // Local and Jira task boards
    case jiraIntegration        // Jira Cloud issue provider for Task Manager
    case workflows              // Recipes of agent steps, loops, parallel reviews and approval gates
    case gitBlame               // Who last changed each line: gutter annotations and status-bar blame
    case containers             // Kubernetes pods and Docker containers, with a shell in one

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .phpIntelligence: return "PHP Intelligence"
        case .pythonIntelligence: return "Python Intelligence"
        case .jsIntelligence: return "JavaScript / TypeScript Intelligence"
        case .swiftIntelligence: return "Swift Intelligence"
        case .symbolIndex: return "Project Symbol Index"
        case .frameworkNavigation: return "Laravel & Symfony Navigation"
        case .diagnostics: return "Live Diagnostics"
        case .gitIntegration: return "Git & Worktrees"
        case .staticAnalysis: return "PHPStan, Psalm & ESLint Inspections"
        case .agents: return "AI Agent Sessions"
        case .codeReview: return "Code Review"
        case .taskManager: return "Task Manager"
        case .jiraIntegration: return "Jira Integration"
        case .workflows: return "Recipes"
        case .gitBlame: return "Git Blame"
        case .containers: return "Kubernetes & Docker"
        }
    }

    public var summary: String {
        switch self {
        case .phpIntelligence: return "Completion, go to definition, find usages and hover via a PHP language server."
        case .pythonIntelligence: return "Completion and navigation for Python via Pyright or pylsp."
        case .jsIntelligence: return "Completion and navigation for JS/TS via typescript-language-server."
        case .swiftIntelligence: return "Completion, go to definition, hover and diagnostics for Swift packages via sourcekit-lsp (ships with the Swift toolchain / Xcode)."
        case .symbolIndex: return "Fast project-wide symbol search. Index is shared between worktrees."
        case .frameworkNavigation: return "Jump from route(), config(), view(), services and Twig/Blade templates to their source."
        case .diagnostics: return "Show errors and warnings from language servers and `php -l` as you type."
        case .gitIntegration: return "Branch indicator, worktree switcher, changed-line markers."
        case .staticAnalysis: return "Runs the project's own PHPStan, Psalm or ESLint on the saved file, with its configuration, and shows findings inline."
        case .agents: return "Run Claude Code, Codex, Copilot and other agents in parallel sessions, each in its own worktree."
        case .codeReview: return "Review GitHub pull requests and GitLab merge requests in a tool window, with an AI review that scores the change and drafts inline comments."
        case .taskManager: return "Track local tasks and start agent sessions directly from a task."
        case .jiraIntegration: return "Connect a Jira Cloud project as a task board and start agent sessions from issues."
        case .workflows: return "Run recipes of agent steps, loops, parallel reviews and approval gates, edited as an outline and stored in .moka/workflows. Read-only steps are enforced by the session policy and a write-protected worktree. Requires the Agents plugin."
        case .gitBlame: return "Who last changed each line and when: gutter annotations (right-click the line numbers) and the caret line's author in the status bar. Click an annotation to open its commit in the Git Log."
        case .containers: return "Browse Kubernetes pods and Docker containers through your own kubectl and docker, and open a shell in one."
        }
    }

    /// Rough cost hint shown in settings.
    public var cost: String {
        switch self {
        case .phpIntelligence, .pythonIntelligence, .jsIntelligence, .swiftIntelligence: return "High (separate process, 100–400 MB)"
        case .symbolIndex: return "Medium (background indexing)"
        case .frameworkNavigation, .diagnostics: return "Low"
        case .gitIntegration: return "Low"
        case .gitBlame: return "Low (runs git blame on open, save and pauses in typing)"
        case .staticAnalysis: return "Medium (runs on save only)"
        case .agents: return "Medium (one agent process per session)"
        case .workflows: return "Medium (one agent process per running step)"
        case .codeReview: return "Low (one agent process per AI review)"
        case .containers: return "Low (runs kubectl / docker on demand)"
        case .taskManager, .jiraIntegration: return "Low"
        }
    }

    /// A saved set of plugins, skipping any this version no longer has (Flows) rather than dropping the whole set.
    static func decodeSet<K: CodingKey>(_ c: KeyedDecodingContainer<K>, forKey key: K) -> Set<PluginID>? {
        guard let raw = try? c.decodeIfPresent([String].self, forKey: key) else { return nil }
        return Set(raw.compactMap(PluginID.init(rawValue:)))
    }

    public static let defaultEnabled: Set<PluginID> = [.phpIntelligence, .swiftIntelligence, .symbolIndex, .frameworkNavigation, .diagnostics, .gitIntegration, .staticAnalysis, .agents, .codeReview, .taskManager, .gitBlame]
}

/// Agent profile and model chosen for a workflow role.
public struct FlowStageChoice: Codable, Hashable, Sendable {
    public var profileID: String
    public var model: String?

    public init(profileID: String, model: String? = nil) {
        self.profileID = profileID
        self.model = model
    }
}

/// Command used to launch a language server.
public struct LanguageServerCommand: Codable, Hashable, Sendable {
    public var executable: String
    public var arguments: [String]
    public init(executable: String, arguments: [String]) { self.executable = executable; self.arguments = arguments }

    public static let intelephense = LanguageServerCommand(executable: "intelephense", arguments: ["--stdio"])
    public static let phpactor = LanguageServerCommand(executable: "phpactor", arguments: ["language-server"])
    public static let pyright = LanguageServerCommand(executable: "pyright-langserver", arguments: ["--stdio"])
    public static let pylsp = LanguageServerCommand(executable: "pylsp", arguments: [])
    public static let typescript = LanguageServerCommand(executable: "typescript-language-server", arguments: ["--stdio"])
    /// Resolved via PATH, falling back to `xcrun --find sourcekit-lsp` (see `Shell.resolveServer`).
    public static let sourcekit = LanguageServerCommand(executable: "sourcekit-lsp", arguments: [])
}

/// Whose shortcuts Moka has.
public enum Keymap: String, Codable, CaseIterable, Sendable {
    case phpstorm, vscode
    public var title: String { self == .phpstorm ? "PhpStorm" : "VS Code" }
}

/// Global, per-user settings. Stored in ~/Library/Application Support/Moka/settings.json.
public struct AppSettings: Codable, Equatable, Sendable {
    /// The code editor's font (PostScript name) and size; also the terminal, diffs and result grids.
    public var fontName: String = "JetBrainsMono-Regular"
    public var fontSize: Double = 13
    /// The interface typeface (a family name, or `UITokens.systemFamily` for SF Pro) and its base size in points.
    /// Read at launch: a change applies when Moka restarts.
    public var interfaceFontFamily: String = UITokens.interfaceDefaultFamily
    public var interfaceFontSize: Double = 11
    public var tabWidth: Int = 4
    public var insertSpaces: Bool = true
    public var keymap: Keymap = .phpstorm
    /// Vim's modes and keys in the code editors.
    public var vimKeys: Bool = false
    public var theme: String = "system"   // system | light | dark
    /// Theme ids used in light and dark appearance (see ThemeRegistry).
    public var lightThemeID: String = BuiltInThemes.lightRoastID
    public var darkThemeID: String = BuiltInThemes.darkRoastID
    /// Global overrides of the active theme's style (nil = use the theme's value). A new install inherits the
    /// theme's Folio II style (islands, 17 pt corners, 9 pt gaps, matte, opaque).
    public var islandsOverride: Bool? = nil
    public var cornerRadiusOverride: Double? = nil
    public var gapOverride: Double? = nil
    public var materialOverride: String? = nil
    public var chromeOpacityOverride: Double? = nil
    public var editorOpacityOverride: Double? = nil
    public var showMinimapLikeOverview: Bool = false
    public var enabledPlugins: Set<PluginID> = PluginID.defaultEnabled
    public var phpServer: LanguageServerCommand = .intelephense
    public var pythonServer: LanguageServerCommand = .pyright
    public var jsServer: LanguageServerCommand = .typescript
    public var swiftServer: LanguageServerCommand = .sourcekit
    public var intelephenseLicenceKey: String? = nil
    public var terminalShell: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    public var jiraSiteURL: String = ""
    public var jiraAccountEmail: String = ""
    public var jiraProjectKey: String = ""
    public var jiraBoardID: Int? = nil
    public var jiraStatusMapping: [String: String] = [:]
    public var excludedFolders: [String] = [".git", "node_modules", ".idea", ".moka", "var/cache", "storage/framework", ".DS_Store", ".build", ".swiftpm", "DerivedData"]
    /// PhpStorm-style auto-save: save files when switching tabs/windows or the app loses focus.
    public var autoSave: Bool = true
    /// Show git blame for the caret line in the status bar.
    public var inlineBlame: Bool = true
    /// Show the Git Blame annotation column in every editor's gutter.
    public var blameAnnotations: Bool = false
    /// AI agent sessions.
    public var defaultAgentProfileID: String = "claude"
    public var maxConcurrentAgents: Int = 6
    public var resumeAgentsOnOpen: Bool = false
    public var agentNotifications: Bool = true
    /// Agents get Moka's symbol search and checks as tools.
    public var agentTools: Bool = true
    public var defaultFinishAction: String = "mr"
    /// User-edited agent profiles; nil means the built-ins.
    public var agentProfiles: [AgentProfile]? = nil
    /// Set once the Agents plugin has been switched on by default for a settings file that predates it.
    public var agentsPluginMigrated: Bool = true
    /// Code review: the agent profile that runs AI reviews (nil = the default agent profile).
    public var reviewAgentProfileID: String? = nil
    /// Code review: the model AI reviews run with unless one is chosen when the review starts (nil = the agent's own).
    public var reviewModel: String? = nil
    /// Workflows launch sheet: suggest a different agent or model for a reviewing role that shares the writer's.
    public var suggestReviewerModel: Bool = true
    /// Agent profiles seen working on this machine (a Check passed or a session connected), for that suggestion.
    public var verifiedAgentProfiles: Set<String> = []
    /// Self-hosted GitLab host used by the Review tab (e.g. gitlab.example.com); empty infers it from the remote.
    public var gitlabHost: String = ""
    /// Set once the Code Review plugin has been switched on by default for a settings file that predates it.
    public var codeReviewPluginMigrated: Bool = true
    /// Same, for the Swift Intelligence plugin.
    public var swiftPluginMigrated: Bool = true
    public var taskManagerPluginMigrated: Bool = true
    public var gitBlamePluginMigrated: Bool = true
    /// Set once OpenCode has been added to a profile list edited before it existed. (The name is the saved key's:
    /// the step once added Xal too.)
    public var opencodeXalProfilesMigrated: Bool = true
    /// Set once a settings file from before Folio II has had its untouched appearance defaults moved to the new ones
    /// (see `migrateToFolio`). Values the user chose are kept.
    public var folioAppearanceMigrated: Bool = true

    /// Profiles in effect: the edited list, or the built-ins.
    public var effectiveAgentProfiles: [AgentProfile] {
        if let p = agentProfiles, !p.isEmpty { return p }
        return AgentProfile.builtIns
    }

    /// The profile that runs AI reviews: the chosen one, else the default agent profile, else the first.
    public var reviewAgentProfile: AgentProfile? {
        let profiles = effectiveAgentProfiles
        if let id = reviewAgentProfileID, let p = profiles.first(where: { $0.id == id }) { return p }
        if let p = profiles.first(where: { $0.id == defaultAgentProfileID }) { return p }
        return profiles.first
    }

    public init() {}

    public func isEnabled(_ p: PluginID) -> Bool { enabledPlugins.contains(p) }

    // Tolerant decoding so new fields don't break old settings files.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings.makeDefault()
        fontName = (try? c.decode(String.self, forKey: .fontName)) ?? d.fontName
        if fontName == "SF Mono" { fontName = d.fontName }   // old default → PhpStorm's JetBrains Mono
        fontSize = (try? c.decode(Double.self, forKey: .fontSize)) ?? d.fontSize
        interfaceFontFamily = (try? c.decode(String.self, forKey: .interfaceFontFamily)) ?? d.interfaceFontFamily
        interfaceFontSize = (try? c.decode(Double.self, forKey: .interfaceFontSize)) ?? d.interfaceFontSize
        tabWidth = (try? c.decode(Int.self, forKey: .tabWidth)) ?? d.tabWidth
        insertSpaces = (try? c.decode(Bool.self, forKey: .insertSpaces)) ?? d.insertSpaces
        keymap = (try? c.decode(Keymap.self, forKey: .keymap)) ?? d.keymap
        vimKeys = (try? c.decode(Bool.self, forKey: .vimKeys)) ?? d.vimKeys
        theme = (try? c.decode(String.self, forKey: .theme)) ?? d.theme
        lightThemeID = (try? c.decode(String.self, forKey: .lightThemeID)) ?? d.lightThemeID
        darkThemeID = (try? c.decode(String.self, forKey: .darkThemeID)) ?? d.darkThemeID
        islandsOverride = try? c.decode(Bool.self, forKey: .islandsOverride)
        cornerRadiusOverride = try? c.decode(Double.self, forKey: .cornerRadiusOverride)
        gapOverride = try? c.decode(Double.self, forKey: .gapOverride)
        materialOverride = try? c.decode(String.self, forKey: .materialOverride)
        chromeOpacityOverride = try? c.decode(Double.self, forKey: .chromeOpacityOverride)
        editorOpacityOverride = try? c.decode(Double.self, forKey: .editorOpacityOverride)
        showMinimapLikeOverview = (try? c.decode(Bool.self, forKey: .showMinimapLikeOverview)) ?? d.showMinimapLikeOverview
        enabledPlugins = PluginID.decodeSet(c, forKey: .enabledPlugins) ?? d.enabledPlugins
        phpServer = (try? c.decode(LanguageServerCommand.self, forKey: .phpServer)) ?? d.phpServer
        pythonServer = (try? c.decode(LanguageServerCommand.self, forKey: .pythonServer)) ?? d.pythonServer
        jsServer = (try? c.decode(LanguageServerCommand.self, forKey: .jsServer)) ?? d.jsServer
        swiftServer = (try? c.decode(LanguageServerCommand.self, forKey: .swiftServer)) ?? d.swiftServer
        intelephenseLicenceKey = try? c.decode(String.self, forKey: .intelephenseLicenceKey)
        terminalShell = (try? c.decode(String.self, forKey: .terminalShell)) ?? d.terminalShell
        jiraSiteURL = (try? c.decode(String.self, forKey: .jiraSiteURL)) ?? d.jiraSiteURL
        jiraAccountEmail = (try? c.decode(String.self, forKey: .jiraAccountEmail)) ?? d.jiraAccountEmail
        jiraProjectKey = (try? c.decode(String.self, forKey: .jiraProjectKey)) ?? d.jiraProjectKey
        jiraBoardID = try? c.decode(Int.self, forKey: .jiraBoardID)
        jiraStatusMapping = (try? c.decode([String: String].self, forKey: .jiraStatusMapping)) ?? d.jiraStatusMapping
        excludedFolders = (try? c.decode([String].self, forKey: .excludedFolders)) ?? d.excludedFolders
        autoSave = (try? c.decode(Bool.self, forKey: .autoSave)) ?? d.autoSave
        inlineBlame = (try? c.decode(Bool.self, forKey: .inlineBlame)) ?? d.inlineBlame
        blameAnnotations = (try? c.decode(Bool.self, forKey: .blameAnnotations)) ?? d.blameAnnotations
        defaultAgentProfileID = (try? c.decode(String.self, forKey: .defaultAgentProfileID)) ?? d.defaultAgentProfileID
        maxConcurrentAgents = (try? c.decode(Int.self, forKey: .maxConcurrentAgents)) ?? d.maxConcurrentAgents
        resumeAgentsOnOpen = (try? c.decode(Bool.self, forKey: .resumeAgentsOnOpen)) ?? d.resumeAgentsOnOpen
        agentTools = (try? c.decode(Bool.self, forKey: .agentTools)) ?? d.agentTools
        agentNotifications = (try? c.decode(Bool.self, forKey: .agentNotifications)) ?? d.agentNotifications
        defaultFinishAction = (try? c.decode(String.self, forKey: .defaultFinishAction)) ?? d.defaultFinishAction
        // Xal is no longer an agent: its saved profiles go, whatever id the user gave them.
        if let saved = try? c.decode([SavedAgentProfile].self, forKey: .agentProfiles) {
            let kept = saved.filter { !$0.isXal }.map(\.profile)
            agentProfiles = kept.isEmpty && !saved.isEmpty ? nil : kept
        }
        folioAppearanceMigrated = (try? c.decode(Bool.self, forKey: .folioAppearanceMigrated)) ?? false
        if !folioAppearanceMigrated { migrateToFolio() }
        opencodeXalProfilesMigrated = (try? c.decode(Bool.self, forKey: .opencodeXalProfilesMigrated)) ?? false
        if !opencodeXalProfilesMigrated {
            if var list = agentProfiles, !list.isEmpty {
                for b in AgentProfile.builtIns where b.id == "opencode" && !list.contains(where: { $0.id == b.id }) { list.append(b) }
                agentProfiles = list
            }
            opencodeXalProfilesMigrated = true
        }
        agentsPluginMigrated = (try? c.decode(Bool.self, forKey: .agentsPluginMigrated)) ?? false
        if !agentsPluginMigrated { enabledPlugins.insert(.agents); agentsPluginMigrated = true }   // new default-on plugin
        reviewAgentProfileID = try? c.decode(String.self, forKey: .reviewAgentProfileID)
        reviewModel = try? c.decode(String.self, forKey: .reviewModel)
        suggestReviewerModel = (try? c.decode(Bool.self, forKey: .suggestReviewerModel)) ?? d.suggestReviewerModel
        verifiedAgentProfiles = ((try? c.decode(Set<String>.self, forKey: .verifiedAgentProfiles)) ?? []).subtracting(["xal"])
        gitlabHost = (try? c.decode(String.self, forKey: .gitlabHost)) ?? d.gitlabHost
        codeReviewPluginMigrated = (try? c.decode(Bool.self, forKey: .codeReviewPluginMigrated)) ?? false
        if !codeReviewPluginMigrated { enabledPlugins.insert(.codeReview); codeReviewPluginMigrated = true }
        swiftPluginMigrated = (try? c.decode(Bool.self, forKey: .swiftPluginMigrated)) ?? false
        if !swiftPluginMigrated { enabledPlugins.insert(.swiftIntelligence); swiftPluginMigrated = true }
        taskManagerPluginMigrated = (try? c.decode(Bool.self, forKey: .taskManagerPluginMigrated)) ?? false
        if !taskManagerPluginMigrated { enabledPlugins.insert(.taskManager); taskManagerPluginMigrated = true }
        gitBlamePluginMigrated = (try? c.decode(Bool.self, forKey: .gitBlamePluginMigrated)) ?? false
        if !gitBlamePluginMigrated { enabledPlugins.insert(.gitBlame); gitBlamePluginMigrated = true }
    }
    private static func makeDefault() -> AppSettings { AppSettings() }

    /// The appearance overrides every install wrote before Folio II, whether or not the user ever opened Settings.
    static let preFolioStyleDefaults: (Bool?, Double?, Double?, String?, Double?, Double?) = (true, 16, 5, "none", 0.5, 0.5)

    /// Moves a pre-Folio settings file onto the Folio II look, once, without touching anything the user chose:
    /// the style overrides go back to the theme's values only when they are exactly the old factory set. Fonts are
    /// the user's and are left alone.
    mutating func migrateToFolio() {
        let old = Self.preFolioStyleDefaults
        if islandsOverride == old.0, cornerRadiusOverride == old.1, gapOverride == old.2, materialOverride == old.3,
           chromeOpacityOverride == old.4, editorOpacityOverride == old.5 {
            islandsOverride = nil; cornerRadiusOverride = nil; gapOverride = nil
            materialOverride = nil; chromeOpacityOverride = nil; editorOpacityOverride = nil
        }
        folioAppearanceMigrated = true
    }

    /// True when any appearance override is set: Settings offers to return to the Folio II values.
    public var hasAppearanceOverrides: Bool {
        islandsOverride != nil || cornerRadiusOverride != nil || gapOverride != nil || materialOverride != nil
            || chromeOpacityOverride != nil || editorOpacityOverride != nil
    }

    /// Clears the appearance overrides so the active theme's Folio II style applies.
    public mutating func resetAppearanceOverrides() {
        islandsOverride = nil; cornerRadiusOverride = nil; gapOverride = nil
        materialOverride = nil; chromeOpacityOverride = nil; editorOpacityOverride = nil
    }

    /// These settings with `other` added to the verified agent profiles.
    public func withVerified(_ other: Set<String>) -> AppSettings {
        var s = self
        s.verifiedAgentProfiles.formUnion(other)
        return s
    }
}

/// A saved agent profile with the runner it named when profiles had one: Xal ran headless, everything else over ACP.
private struct SavedAgentProfile: Decodable {
    let profile: AgentProfile
    let isXal: Bool

    private enum Keys: String, CodingKey { case runner }

    init(from decoder: Decoder) throws {
        profile = try AgentProfile(from: decoder)
        let runner = try? decoder.container(keyedBy: Keys.self).decode(String.self, forKey: .runner)
        isXal = profile.id == "xal" || runner == "xalHeadless"
    }
}

/// How picky the AI reviewer is: what it reports, and what Moka keeps of what it reports.
public enum ReviewLevel: String, Codable, CaseIterable, Sendable {
    /// Bugs, security holes, data loss, regressions, and the change not doing what its goal asks.
    case essential
    /// Essential, plus likely problems: missing error handling, unhandled edge cases, risky assumptions.
    case balanced
    /// Balanced, plus maintainability, test gaps, naming and clarity.
    case thorough

    public var title: String {
        switch self {
        case .essential: return "Essential"
        case .balanced: return "Balanced"
        case .thorough: return "Thorough"
        }
    }

    /// Whether a finding of this severity and category (their raw values) is reported at this level.
    public func admits(severity: String, category: String) -> Bool {
        switch self {
        case .thorough:
            return true
        case .balanced:
            return severity != "info" && !["maintainability", "documentation", "testing"].contains(category)
        case .essential:
            if category == "goal" { return true }
            return ["critical", "high", "medium"].contains(severity)
                && ["correctness", "security", "performance", "unknown"].contains(category)
        }
    }
}

/// Per-project settings that teams can commit: `<repo>/.moka/project.json`.
public struct ProjectSettings: Codable, Equatable, Sendable {
    /// Command run in a fresh worktree after creation (e.g. "composer install").
    public var worktreeSetupCommand: String? = nil
    /// Untracked files copied from the main checkout into new worktrees.
    public var worktreeCopyFiles: [String] = [".env", ".env.local", "auth.json"]
    /// Where new worktrees are created. Relative paths resolve against the repo's parent folder.
    public var worktreeDirectory: String? = nil
    /// Extra excluded folders for this project.
    public var excludedFolders: [String] = []
    /// Plugins force-disabled for this project.
    public var disabledPlugins: Set<PluginID> = []
    /// Agent profile/model per workflow role id (Settings › Workflows); a step's own profile or model overrides it.
    public var workflowRoleAgents: [String: FlowStageChoice] = [:]
    /// Give every agent Moka starts this project's instruction files and `.moka/steering/` rules.
    public var projectInstructions: Bool = true
    /// How picky AI reviews of this project are (Settings › Code Review); shared with the team.
    public var reviewLevel: ReviewLevel = .balanced
    /// The command recipes run in a run's worktree to test the project (Settings › Recipes); nil or empty: a recipe's
    /// validator agent runs the tests.
    public var testCommand: String? = nil

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        worktreeSetupCommand = try? c.decode(String.self, forKey: .worktreeSetupCommand)
        worktreeCopyFiles = (try? c.decode([String].self, forKey: .worktreeCopyFiles)) ?? [".env", ".env.local", "auth.json"]
        worktreeDirectory = try? c.decode(String.self, forKey: .worktreeDirectory)
        excludedFolders = (try? c.decode([String].self, forKey: .excludedFolders)) ?? []
        disabledPlugins = PluginID.decodeSet(c, forKey: .disabledPlugins) ?? []
        workflowRoleAgents = (try? c.decodeIfPresent([String: FlowStageChoice].self, forKey: .workflowRoleAgents)) ?? [:]
        projectInstructions = (try? c.decodeIfPresent(Bool.self, forKey: .projectInstructions)) ?? true
        reviewLevel = (try? c.decodeIfPresent(ReviewLevel.self, forKey: .reviewLevel)) ?? .balanced
        testCommand = try? c.decodeIfPresent(String.self, forKey: .testCommand)
        // Flows were removed: their stage agents become the matching roles' unless the user set those.
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        let flowAgents = (try? legacy.decodeIfPresent([String: FlowStageChoice].self, forKey: .flowDefaults)) ?? [:]
        for (stage, role) in [("plan", "planner"), ("code", "coder"), ("review", "reviewer")] where workflowRoleAgents[role] == nil {
            if let choice = flowAgents[stage] { workflowRoleAgents[role] = choice }
        }
    }

    private enum LegacyKeys: String, CodingKey { case flowDefaults }

    private enum CodingKeys: String, CodingKey {
        case worktreeSetupCommand, worktreeCopyFiles, worktreeDirectory, excludedFolders, disabledPlugins, workflowRoleAgents,
             projectInstructions, reviewLevel, testCommand
    }
}
