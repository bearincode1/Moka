import AppKit
import SwiftUI
import IDEmCore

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
