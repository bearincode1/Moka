import AppKit
import MokaCore
import MokaDatabase

/// Standalone Database windows (a built-in DataGrip): global connections, or a project's connections.
extension AppDelegate {
    /// Window › Database Explorer: connections not tied to any project.
    @objc func openDatabaseExplorer(_ sender: Any?) {
        Self.showGlobalDatabaseWindow()
    }

    /// The global connections store, created once and shared by the Database Explorer window and Search Everywhere.
    static let globalDatabaseStore = ConnectionStore(fileURL: AppEnvironment.shared.store.baseURL.appendingPathComponent("databases.json"))

    @discardableResult
    static func showGlobalDatabaseWindow() -> DatabaseWindowController {
        DatabaseWindowController.show(store: globalDatabaseStore, projectRoot: nil,
                                             settings: AppEnvironment.shared.settings, title: "Database Explorer")
    }
}

extension ProjectWindowController {
    var databaseStoreURL: URL {
        environment.store.baseURL.appendingPathComponent("projects/\(project.id.uuidString)-databases.json")
    }

    /// Opens this project's data sources in their own window.
    func openProjectDatabaseWindow() {
        DatabaseWindowController.show(store: projectDatabaseStore, projectRoot: project.rootPath,
                                      settings: settings, title: "Database — \(project.name)",
                                      assistantAllowed: !projectSettings.disabledPlugins.contains(.agents))
    }
}
