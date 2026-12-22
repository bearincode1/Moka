import AppKit
import MokaCore
import MokaContainers

// MARK: - Kubernetes & Docker plugin (Containers tool window)

extension ProjectWindowController {
    static func containersEnabled(settings: AppSettings, projectSettings: ProjectSettings) -> Bool {
        settings.isEnabled(.containers) && !projectSettings.disabledPlugins.contains(.containers)
    }

    var containersEnabled: Bool { Self.containersEnabled(settings: settings, projectSettings: projectSettings) }

    /// The Containers panel, created once and loaded on creation. nil while the plugin is off.
    func makeContainersPanel() -> ContainersPanel? {
        guard containersEnabled else { return nil }
        if let containersPanel { return containersPanel }
        let runner = containersRunner
        let panel = ContainersPanel(kube: KubeClient(runner: runner), docker: DockerClient(runner: runner),
                                    memory: ContainersMemory(projectID: project.id.uuidString))
        panel.onOpenShell = { [weak self] target in
            guard let self else { return }
            self.openContainerShell(target) { Self.confirmProductionShell($0, window: self.window) }
        }
        containersPanel = panel
        Task { await panel.reload() }
        return panel
    }

    /// Plugin switched on or off (globally or for this project): the stripe button follows, and turning it off
    /// closes the tool window and drops the panel.
    func containersSettingsChanged() {
        leftStripe.setHidden(.containers, !containersEnabled)
        guard !containersEnabled else { return }
        if visibleTool(at: .right) == .containers { hideDock(.right) }
        containersPanel = nil
    }

    @objc func showContainersTool(_ sender: Any?) {
        guard containersEnabled else { return }
        toggleTool(.containers)
    }

    /// Opens a shell in a new Terminal tab. A production target asks `confirm` first and opens nothing on No.
    func openContainerShell(_ target: ShellTarget, confirm: (ShellTarget) -> Bool) {
        if target.isProduction && !confirm(target) { return }
        guard let current else { return }
        displayConversation(false)
        setBottomTool(.terminal)
        terminalPanel.show(worktreePath: current.path, createIfEmpty: false)
        terminalPanel.runInDedicatedTab(named: target.tabTitle, command: target.command, reuse: false,
                                        production: target.isProduction)
    }

    /// "Open a shell in production?" with Cancel as the default button.
    static func confirmProductionShell(_ target: ShellTarget, window: NSWindow?) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Open a shell in production?"
        if case let .pod(context, _, pod, _) = target {
            alert.informativeText = "You'll be in pod \(pod) on \(context)."
        }
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Open Shell")
        alert.buttons[1].hasDestructiveAction = true
        return alert.runInStyle() == .alertSecondButtonReturn
    }
}
