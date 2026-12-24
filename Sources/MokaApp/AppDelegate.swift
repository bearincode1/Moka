import AppKit
import MokaContainers
import MokaCore
import MokaDatabase

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var projectWindows: [ProjectWindowController] = []
    private var welcome: WelcomeWindowController?
    private var settingsWindow: SettingsWindowController?
    private var openLastKey = "MokaOpenProjects"
    private var themeStore: ThemeStore?
    private var themeWatcher: FileWatcher?
    private var appearanceObserver: NSKeyValueObservation?

    /// Dictation needs the app bundle's usage strings; a `swift run` binary keeps the inert controller and shows no
    /// microphone buttons.
    private func startDictation() {
        guard DictationAvailability.bundleAllows(bundleURL: Bundle.main.bundleURL, info: Bundle.main.infoDictionary) else { return }
        let controller = DictationController(engine: SpeechDictationEngine(), isAvailable: { true })
        controller.onDenied = {
            let alert = NSAlert()
            alert.messageText = "Moka can't use the microphone"
            alert.informativeText = "Allow Microphone and Speech Recognition for Moka in System Settings to dictate."
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
            guard alert.runInStyle() == .alertFirstButtonReturn,
                  let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else { return }
            NSWorkspace.shared.open(url)
        }
        DictationController.shared = controller
    }

    /// Before any window exists: views take their fonts and heights from `UI.Font` when they are built. A project opened
    /// from Finder or the command line arrives (`openFile`) before `applicationDidFinishLaunching`.
    func applicationWillFinishLaunching(_ notification: Notification) {
        BundledFonts.register()
        let settings = AppEnvironment.shared.settings
        UITokens.interface = UITokens.Interface(settingsFamily: settings.interfaceFontFamily, size: settings.interfaceFontSize)
        startThemes()
        ChromeTheme.applyAppearanceSetting(AppEnvironment.shared.settings.theme)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let consolePalette = PaletteController()
        DatabaseWindowController.searchHandler = { ConsoleSearch.showPalette(over: $0, palette: consolePalette) }
        NotificationCenter.default.addObserver(forName: .mokaSettingsChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                ChromeTheme.applyAppearanceSetting(AppEnvironment.shared.settings.theme)
                if let menu = NSApp.mainMenu { MainMenu.apply(AppEnvironment.shared.settings.keymap, to: menu) }
            }
        }
        NSApp.mainMenu = MainMenu.build()
        AgentCenter.shared.installDelegate()
        startDictation()
        AutomationHarness.startIfRequested()
        // Command-line / Finder: `moka /path/to/project`
        let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
        var opened = false
        for a in args where FileManager.default.fileExists(atPath: a) {
            openProject(path: (a as NSString).expandingTildeInPath)
            opened = true
        }
        if !opened, let last = UserDefaults.standard.stringArray(forKey: openLastKey) {
            for p in last where FileManager.default.fileExists(atPath: p) {
                openProject(path: p)
                opened = true
            }
        }
        if !opened { showWelcome(nil) }
        NSApp.activate(ignoringOtherApps: true)
        let shell = AppEnvironment.shared.settings.terminalShell
        Task { if await LoginEnvironment.learnPath(of: shell) { projectWindows.forEach { $0.toolsFound() } } }
    }

    /// Loads user themes and re-applies them live whenever the themes directory changes or the selection changes.
    private func startThemes() {
        let store = AppEnvironment.shared.themeStore
        try? FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        themeStore = store
        ThemeRegistry.shared.apply(settings: AppEnvironment.shared.settings)
        store.reload()
        themeWatcher = FileWatcher(path: store.directory.path) { changes in
            guard changes.paths.contains(where: { $0.lowercased().hasSuffix(".json") }) else { return }
            let before = ThemeRegistry.shared.generation
            store.reload()
            MainActor.assumeIsolated { if ThemeRegistry.shared.generation != before { ThemeApplier.reapplyAll() } }
        }
        // Light or dark, chosen here or by the system: the same sweep as for another theme, once the views have the new appearance.
        appearanceObserver = NSApp.observe(\.effectiveAppearance) { _, _ in
            DispatchQueue.main.async { ThemeApplier.reapplyAll() }
        }
        NotificationCenter.default.addObserver(forName: .mokaSettingsChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let reg = ThemeRegistry.shared, before = reg.generation
                reg.apply(settings: AppEnvironment.shared.settings)
                DatabaseWindowController.apply(settings: AppEnvironment.shared.settings)
                if reg.generation != before { ThemeApplier.reapplyAll() }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWelcome(nil) }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        UserDefaults.standard.set(projectWindows.map { $0.project.rootPath }, forKey: openLastKey)
        for w in projectWindows where !w.confirmCloseAll() { Relaunch.pending = false; return .terminateCancel }
        guard DatabaseWindowController.confirmCloseAll() else { Relaunch.pending = false; return .terminateCancel }
        for w in projectWindows { w.shutdown() }
        Task { await DatabaseWindowController.closeAll() }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        LocalHistory.flush()
        Relaunch.launchIfPending()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        openProject(path: filename)
        return true
    }

    // MARK: Projects

    func openProject(path: String) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return }
        let root = isDir.boolValue ? path : (path as NSString).deletingLastPathComponent
        let normalized = canonicalPath(root)
        if let existing = projectWindows.first(where: { $0.project.rootPath == normalized || $0.knowsWorktree(path: normalized) }) {
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            if !isDir.boolValue { existing.openFile(path) }
            return
        }
        let record = AppEnvironment.shared.store.touchProject(path: normalized)
        let controller = ProjectWindowController(project: record)
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.projectWindows.removeAll { $0 === controller }
            if self.projectWindows.isEmpty {
                UserDefaults.standard.set([String](), forKey: self.openLastKey)
                self.showWelcome(nil)
            }
        }
        projectWindows.append(controller)
        controller.showWindow(nil)
        if !isDir.boolValue { controller.openFile(path) }
        welcome?.close()
        rebuildRecentMenu()
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a project folder"
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url {
            openProject(path: url.path)
        }
    }

    @objc func showWelcome(_ sender: Any?) {
        if welcome == nil {
            welcome = WelcomeWindowController(
                open: { [weak self] path in self?.openProject(path: path) },
                browse: { [weak self] in self?.openDocument(nil) })
        }
        welcome?.reload()
        welcome?.showWindow(nil)
        welcome?.window?.center()
        welcome?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func goToNextWaiting(_ sender: Any?) {
        guard !AgentCenter.shared.goToNextWaiting() else { return }
        NSSound.beep()
        (NSApp.keyWindow?.windowController as? ProjectWindowController)?.statusBar.progress.stringValue = "No session waits for you"
    }

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil { settingsWindow = SettingsWindowController() }
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    /// Opens Settings at one category (the launch sheet's Set… opens Recipes).
    func showSettings(at destination: SettingsDestination) {
        if settingsWindow == nil { settingsWindow = SettingsWindowController() }
        settingsWindow?.show(destination)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func openRecent(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { openProject(path: path) }
    }

    func rebuildRecentMenu() {
        guard let item = NSApp.mainMenu?.item(withTitle: "File")?.submenu?.item(withTitle: "Open Recent"),
              let menu = item.submenu else { return }
        menu.removeAllItems()
        for r in AppEnvironment.shared.store.recentProjects().prefix(15) {
            let mi = NSMenuItem(title: "\(r.name) — \((r.rootPath as NSString).abbreviatingWithTildeInPath)", action: #selector(openRecent(_:)), keyEquivalent: "")
            mi.representedObject = r.rootPath
            mi.target = self
            menu.addItem(mi)
        }
    }

    func applicationWillBecomeActive(_ notification: Notification) { rebuildRecentMenu() }
}
