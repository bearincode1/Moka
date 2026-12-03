import AppKit
import SwiftUI
import IDEmCore
import IDEmAgents
import IDEmCodeReview

@MainActor
final class SettingsModel: ObservableObject {
    @Published var settings: AppSettings = AppEnvironment.shared.settings {
        didSet { AppEnvironment.shared.update { $0 = settings } }
    }
    @Published var installed: [String: Bool] = [:]

    func refreshInstalled() {
        var m: [String: Bool] = [:]
        for exe in [settings.phpServer.executable, settings.pythonServer.executable, settings.jsServer.executable, "php", "rg", "git"] {
            m[exe] = Shell.which(exe) != nil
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

    func resetProfiles() { settings.agentProfiles = nil }

    /// Launches the agent and runs ACP `initialize` (15 s timeout), then stops it. Returns nil on success, else the error.
    nonisolated static func checkProfile(_ p: AgentProfile) async -> String? {
        let client = ACPClient(profile: p, cwd: NSHomeDirectory())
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

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        TabView {
            editorTab.tabItem { Label("Editor", systemImage: "textformat") }
            pluginsTab.tabItem { Label("Plugins", systemImage: "puzzlepiece.extension") }
            serversTab.tabItem { Label("Language Servers", systemImage: "server.rack") }
            AgentsSettingsView(model: model).tabItem { Label("Agents", systemImage: "sparkles") }
            ReviewSettingsView(model: model).tabItem { Label("Review", systemImage: "arrow.triangle.pull") }
        }
        .padding(16)
        .frame(width: 620, height: 520)
        .onAppear { model.refreshInstalled() }
    }

    private var editorTab: some View {
        Form {
            Picker("Theme", selection: $model.settings.theme) {
                Text("Sync with macOS").tag("system")
                Text("Dark").tag("dark")
                Text("Light").tag("light")
            }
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
                        Text(p.title).font(.system(size: 13, weight: .medium))
                        Text(p.summary).font(.caption).foregroundStyle(.secondary)
                        Text("Cost: \(p.cost)").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .toggleStyle(.switch)
                .padding(.vertical, 3)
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
                .font(.system(size: 13, weight: .semibold))
            TextField("Command", text: Binding(get: { p.command }, set: { v in model.updateProfile(p.id) { $0.command = v } }))
                .font(.system(.body, design: .monospaced))
            TextField("Arguments (space separated)", text: Binding(
                get: { p.args.joined(separator: " ") },
                set: { v in model.updateProfile(p.id) { $0.args = v.split(whereSeparator: \.isWhitespace).map(String.init) } }))
                .font(.system(.body, design: .monospaced))
            TextField("Environment (KEY=value, comma separated)", text: Binding(
                get: { p.env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ") },
                set: { v in
                    model.updateProfile(p.id) { prof in
                        var env: [String: String] = [:]
                        for pair in v.split(separator: ",") {
                            let kv = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                            if kv.count == 2, !kv[0].isEmpty { env[kv[0]] = kv[1] }
                        }
                        prof.env = env
                    }
                }))
                .font(.system(.body, design: .monospaced))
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
    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "IDEm Settings"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.contentViewController = NSHostingController(rootView: SettingsView(model: model))
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        model.refreshInstalled()
        super.showWindow(sender)
    }
}
