import AppKit
import MokaContainers
import MokaCore
import MokaLSP

/// Above an editor whose language server is not installed, or is turned off: without it there are no suggestions or
/// errors, and nothing else in the editor says why.
@MainActor final class MissingServerBar: EditorNoticeBar {
    var onInstall: (() -> Void)?
    var onTurnOn: (() -> Void)?
    var onDismiss: (() -> Void)?
    private let install = FlatButton(title: "Install in Terminal", style: .primary, size: .small, target: nil, action: #selector(installTapped))
    private let turnOn = FlatButton(title: "Turn On", style: .primary, size: .small, target: nil, action: #selector(turnOnTapped))
    private let dismiss = FlatButton(title: "Dismiss", style: .secondary, size: .small, target: nil, action: #selector(dismissTapped))

    init() { super.init(symbol: "info.circle", tint: UI.Status.info, buttons: [dismiss, turnOn, install]) }
    required init?(coder: NSCoder) { fatalError() }

    var offersInstall: Bool { !install.isHidden }
    var offersTurnOn: Bool { !turnOn.isHidden }

    func show(language: String, server: String, canInstall: Bool, installing: Bool) {
        let name = (server as NSString).lastPathComponent
        install.isHidden = installing || !canInstall
        turnOn.isHidden = true
        if installing {
            say("Installing \(name) in the terminal…", more: "Open files connect to it by themselves.")
        } else {
            say("\(language) needs \(name) for suggestions and errors.", more: "It is not installed.")
        }
    }

    func showTurnedOff(language: String) {
        install.isHidden = true
        turnOn.isHidden = false
        say("\(language) suggestions and errors are turned off.", more: "They come from a program of their own, which takes some memory. Settings → Plugins turns it off again.")
    }

    @objc private func installTapped() { onInstall?() }
    @objc private func turnOnTapped() { onTurnOn?() }
    @objc private func dismissTapped() { onDismiss?() }
}

/// The servers, by executable, and the plugins, by id, whose notice the user does not want to see again. The status bar
/// still names a missing server.
enum MissingServer {
    private static let key = "dismissedMissingServers"
    static func isDismissed(_ server: String) -> Bool { (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(server) }
    static func setDismissed(_ server: String, _ on: Bool) {
        let others = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { $0 != server }
        UserDefaults.standard.set(on ? others + [server] : others, forKey: key)
    }
}

extension ProjectWindowController {
    /// Shows or hides the notice above each editor, for the file it has in front.
    func updateServerBars() {
        guard let current else { return }
        if let side = sideEditor {
            showMissingServer(for: current.activeDocument, in: side.area)
        } else {
            for (pane, area) in editorAreas {
                showMissingServer(for: current.panes.selected(in: pane).flatMap(current.document(for:)), in: area)
            }
        }
    }

    private func showMissingServer(for doc: Document?, in area: EditorArea) {
        guard let doc else { area.showsServerBar = false; return }
        if let plugin = current.lsp.pluginOffByDefault(for: doc.language), !MissingServer.isDismissed(plugin.rawValue) {
            area.serverBar.showTurnedOff(language: doc.language.displayName)
            area.serverBar.onTurnOn = { [weak self] in self?.environment.update { $0.enabledPlugins.insert(plugin) } }
            area.serverBar.onDismiss = { [weak self] in
                MissingServer.setDismissed(plugin.rawValue, true)
                self?.updateServerBars()
            }
            area.showsServerBar = true
            return
        }
        guard case .notInstalled = current.lsp.status(for: doc.language) else { area.showsServerBar = false; return }
        let server = serverName(for: doc.language), language = doc.language
        let installing = serverWaits[server] != nil
        guard installing || !MissingServer.isDismissed(server) else { area.showsServerBar = false; return }
        area.serverBar.show(language: language.displayName, server: server,
                            canInstall: LSPClient.installCommand(for: server) != nil, installing: installing)
        area.serverBar.onInstall = { [weak self] in self?.installServer(of: language) }
        area.serverBar.onDismiss = { [weak self] in
            MissingServer.setDismissed(server, true)
            self?.serverWaits.removeValue(forKey: server)?.cancel()
            self?.updateServerBars()
        }
        area.showsServerBar = true
    }

    /// Runs the install command in a terminal tab of its own, in sight, and connects the open files once it is done.
    func installServer(of language: Language) {
        let server = serverName(for: language)
        guard let command = LSPClient.installCommand(for: server) else { return }
        setBottomTool(.terminal)
        // A tab for each server: running something else in the same one would stop the install going on there.
        terminalPanel.runInDedicatedTab(named: "Install \((server as NSString).lastPathComponent)", command: command)
        waitForServer(of: language)
    }

    /// Looks for the server until it is there, for ten minutes: installing it also takes the user's password or a slow
    /// network at times, and nothing tells when the command ends.
    func waitForServer(of language: Language, every seconds: Double = 2) {
        let server = serverName(for: language)
        serverWaits[server]?.cancel()
        let shell = settings.terminalShell
        serverWaits[server] = Task { [weak self] in
            let end = Date().addingTimeInterval(600)
            var found = false, nextLook = Date()
            while !found, !Task.isCancelled, Date() < end {
                if Date() >= nextLook {   // it may also have been Node that was missing, and its folder is a new one
                    nextLook = Date().addingTimeInterval(60)
                    Task.detached(priority: .utility) { await LoginEnvironment.learnPath(of: shell) }
                }
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                found = await Task.detached(priority: .utility) { Shell.resolveServer(server) != nil }.value
            }
            guard !Task.isCancelled, let self else { return }
            self.serverWaits[server] = nil
            if found { self.connectOpenFiles(in: self.current) }
            self.updateServerBars()
        }
        updateServerBars()
    }

    /// There are more folders to find programs in than when the files were opened.
    func toolsFound() {
        guard let current else { return }
        connectOpenFiles(in: current)
        updateServerBars()
    }

    /// Opens in their server the documents that are not yet: it was missing, or stopped while the worktree was away.
    func connectOpenFiles(in ctx: WorktreeContext) {
        for doc in ctx.documents where !doc.lspOpened { Task { await self.lspOpen(doc, in: ctx) } }
    }
}
