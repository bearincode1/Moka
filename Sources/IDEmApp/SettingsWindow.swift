import AppKit
import SwiftUI
import IDEmCore
import IDEmAgents
import IDEmCodeReview
import IDEmTasks

@MainActor
final class SettingsModel: ObservableObject {
    @Published var settings: AppSettings = AppEnvironment.shared.settings {
        didSet { AppEnvironment.shared.update { $0 = settings } }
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
        // A scratch directory: the agent under test must not get the user's home as its working directory.
        let scratch = NSTemporaryDirectory() + "idem-agent-check-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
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

    func binding(_ p: PluginID) -> Binding<Bool> {
        Binding(get: { self.settings.enabledPlugins.contains(p) },
                set: { on in
                    if on { self.settings.enabledPlugins.insert(p) } else { self.settings.enabledPlugins.remove(p) }
                })
    }
}

/// Theme tokens for SwiftUI (follows light/dark through `colorScheme`).
enum SettingsStyle {
    static func chrome(_ scheme: ColorScheme) -> ChromeTheme { ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark) }
    static func color(_ pick: (ChromeTheme) -> NSColor, _ scheme: ColorScheme) -> Color { Color(nsColor: pick(chrome(scheme))) }
}

/// Flat text tabs with an accent underline, matching `FlatTabBar` in the IDE chrome.
struct SettingsTabBar: View {
    let titles: [String]
    @Binding var selection: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: UI.Space.xs) {
            ForEach(titles.indices, id: \.self) { i in
                Button { selection = i } label: {
                    Text(titles[i])
                        .font(.system(size: UI.Font.base, weight: i == selection ? .semibold : .regular))
                        .foregroundColor(SettingsStyle.color(i == selection ? \.text : \.secondaryText, scheme))
                        .padding(.horizontal, UI.Space.m)
                        .frame(height: UI.Control.header)
                        .overlay(alignment: .bottom) {
                            if i == selection { SettingsStyle.color(\.accent, scheme).frame(height: 2).padding(.horizontal, UI.Space.xs) }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, UI.Space.s)
        .background(SettingsStyle.color(\.panel, scheme))
        .overlay(alignment: .bottom) { SettingsStyle.color(\.border, scheme).frame(height: 1) }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var appearance: AppearanceModel
    @State private var tab = 0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            SettingsTabBar(titles: ["Appearance", "Editor", "Plugins", "Language Servers", "Agents", "Review", "Tasks & Jira"], selection: $tab)
            Group {
                switch tab {
                case 0: AppearanceSettingsView(model: appearance)
                case 1: editorTab
                case 2: pluginsTab.padding(UI.Space.l)
                case 3: serversTab
                case 4: AgentsSettingsView(model: model)
                case 5: ReviewSettingsView(model: model)
                default: TaskManagerSettingsView(model: model)
                }
            }
            .font(.system(size: UI.Font.base))
            .scrollContentBackground(.hidden)
            .background(SettingsStyle.color(\.editor, scheme))
        }
        .frame(width: 620, height: 520)
        .onAppear { model.refreshInstalled() }
    }

    private var editorTab: some View {
        Form {
            TextField("Font (PostScript name)", text: $model.settings.fontName)
            Stepper("Font size: \(Int(model.settings.fontSize))", value: $model.settings.fontSize, in: 8...32)
            Stepper("Tab width: \(model.settings.tabWidth)", value: $model.settings.tabWidth, in: 1...8)
            Toggle("Indent with spaces", isOn: $model.settings.insertSpaces)
            Toggle("Save files automatically (when switching tabs, windows or apps)", isOn: $model.settings.autoSave)
            Toggle("Show git blame for the current line in the status bar", isOn: $model.settings.inlineBlame)
            TextField("Terminal shell", text: $model.settings.terminalShell)
            TextField("Excluded folders (comma separated)", text: Binding(
                get: { model.settings.excludedFolders.joined(separator: ", ") },
                set: { model.settings.excludedFolders = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }))
        }
        .formStyle(.grouped)
    }

    private var pluginsTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Built-in plugins. Turn off what you don't need to keep IDEm as light as possible.")
                .font(.callout).foregroundStyle(.secondary)
            List(PluginID.allCases) { p in
                Toggle(isOn: model.binding(p)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.title).font(.system(size: UI.Font.base, weight: .medium))
                        Text(p.summary).font(.caption).foregroundStyle(.secondary)
                        Text("Cost: \(p.cost)").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .toggleStyle(.switch)
                .padding(.vertical, UI.Space.xs)
            }
        }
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
                .foregroundStyle(model.installed[exe] == true ? .green : .orange)
            Text(exe).font(.system(.body, design: .monospaced))
            Spacer()
            if model.installed[exe] != true {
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
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .frame(height: 54)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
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
                Toggle("Notify when a session needs me or finishes", isOn: $model.settings.agentNotifications)
                Toggle("Resume interrupted sessions when a project opens", isOn: $model.settings.resumeAgentsOnOpen)
                Picker("Default finish action", selection: $model.settings.defaultFinishAction) {
                    Text("Open merge request").tag("mr")
                    Text("Merge locally").tag("merge")
                }
            }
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
        VStack(alignment: .leading, spacing: 6) {
            TextField("Name", text: Binding(get: { p.name }, set: { v in model.updateProfile(p.id) { $0.name = v } }))
                .font(.system(size: UI.Font.base, weight: .semibold))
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
            HStack {
                Button(checking.contains(p.id) ? "Checking…" : "Check") { check(p) }
                    .disabled(checking.contains(p.id))
                if let r = results[p.id] {
                    Image(systemName: r == "OK" ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(r == "OK" ? .green : .red)
                    Text(r).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func check(_ p: AgentProfile) {
        checking.insert(p.id)
        results[p.id] = nil
        Task {
            let err = await SettingsModel.checkProfile(p)
            results[p.id] = err ?? "OK"
            checking.remove(p.id)
        }
    }
}

/// Settings › Review: which agent runs AI reviews, and the guidelines sent with every review.
struct ReviewSettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section("AI review") {
                Picker("Review agent", selection: Binding(
                    get: { model.settings.reviewAgentProfileID ?? "" },
                    set: { model.settings.reviewAgentProfileID = $0.isEmpty ? nil : $0 })) {
                    Text("Default agent").tag("")
                    ForEach(model.settings.effectiveAgentProfiles) { Text($0.name).tag($0.id) }
                }
                Text("A review runs the agent once, read-only, in a temporary worktree of the request's head revision. Nothing is posted unless you post it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Review guidelines") {
                Text(ReviewGuidelines.fileURL.path)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                HStack {
                    Button("Open in Editor") { NSWorkspace.shared.open(ReviewGuidelines.fileURL) }
                    Button("Reset to Default") {
                        try? ReviewGuidelines.resetToDefault()
                        NSWorkspace.shared.activateFileViewerSelecting([ReviewGuidelines.fileURL])
                    }
                }
                Text("Sent with every review prompt. Edit it to change what the reviewer flags and how it writes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { _ = ReviewGuidelines.load() }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController {
    private let model = SettingsModel()
    private lazy var appearance = AppearanceModel.live(settings: model)
    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "IDEm Settings"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.contentViewController = NSHostingController(rootView: SettingsView(model: model, appearance: appearance))
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        model.refreshInstalled()
        super.showWindow(sender)
    }
}
