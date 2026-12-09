import AppKit
import IDEmCore
import IDEmDatabase

/// Standalone Database windows (a built-in DataGrip): global connections, or a project's connections.
extension AppDelegate {
    /// Window › Database Explorer: connections not tied to any project.
    @objc func openDatabaseExplorer(_ sender: Any?) {
        let url = AppEnvironment.shared.store.baseURL.appendingPathComponent("databases.json")
        DatabaseWindowController.show(store: ConnectionStore(fileURL: url), projectRoot: nil,
                                      settings: AppEnvironment.shared.settings, title: "Database Explorer")
    }
}

extension ProjectWindowController {
    var databaseStoreURL: URL {
        AppEnvironment.shared.store.baseURL.appendingPathComponent("projects/\(project.id.uuidString)-databases.json")
    }

    /// Opens this project's data sources in their own window.
    func openProjectDatabaseWindow() {
        DatabaseWindowController.show(store: ConnectionStore(fileURL: databaseStoreURL), projectRoot: project.rootPath,
                                      settings: settings, title: "Database — \(project.name)",
                                      assistantAllowed: !projectSettings.disabledPlugins.contains(.agents))
    }
}
