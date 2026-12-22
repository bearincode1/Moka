import Foundation
import MokaCore
import SwiftUI

/// Settings › Agents › Project instructions: the project's switch (`ProjectSettings.projectInstructions`) and what
/// Moka found to give agents — bridged root files and `.moka/steering/` rules — plus the files it could not use.
@MainActor
final class ProjectInstructionsSettingsModel: ObservableObject {
    /// What a saver throws when its project window has closed: the edit has nowhere to go.
    struct ProjectClosed: Error {}

    let projectName: String
    /// `<project>/.moka/project.json`, named in a save error.
    let settingsFile: String
    /// Each file found, with how it is used: "bridged", "always" or "fileMatch: <patterns>".
    let found: [(path: String, mode: String)]
    let warnings: [String]
    @Published private(set) var enabled: Bool
    @Published private(set) var saveError: String?
    @Published private(set) var projectClosed = false
    var onProjectClosed: (() -> Void)?
    private let save: (Bool) throws -> Void

    init(projectName: String, root: String, enabled: Bool, save: @escaping (Bool) throws -> Void) {
        self.projectName = projectName
        self.settingsFile = (root as NSString).appendingPathComponent(".moka/project.json")
        self.enabled = enabled
        self.save = save
        let scan = ProjectInstructions.scan(root: root)
        var found = scan.bridged.map { (path: $0.path, mode: "bridged") }
        for file in scan.steering {
            switch file.inclusion {
            case .always: found.append((file.path, "always"))
            case .fileMatch(let patterns): found.append((file.path, "fileMatch: " + patterns.joined(separator: ", ")))
            }
        }
        self.found = found
        self.warnings = scan.warnings
    }

    func setEnabled(_ on: Bool) {
        guard on != enabled, !projectClosed else { return }
        do {
            try save(on)
            enabled = on
            saveError = nil
        } catch is ProjectClosed {
            projectClosed = true
            onProjectClosed?()
        } catch {
            saveError = "Couldn't save to \(settingsFile): \(error.localizedDescription)"
        }
    }
}

/// The Project instructions section of Settings › Agents.
struct ProjectInstructionsSection: View {
    let model: ProjectInstructionsSettingsModel?

    var body: some View {
        if let model {
            ProjectInstructionsRows(model: model)
        } else {
            SettingsSection("Project instructions") {
                SettingsNote("Open a project to see the instructions Moka gives its agents.")
            }
        }
    }
}

private struct ProjectInstructionsRows: View {
    @ObservedObject var model: ProjectInstructionsSettingsModel

    var body: some View {
        SettingsSection("Project instructions · \(model.projectName)") {
            SettingsSwitch("Give agents this project's instructions",
                           caption: "Agents that do not read a file by themselves get it before their first prompt: AGENTS.md, CLAUDE.md, "
                               + "GEMINI.md, .github/copilot-instructions.md and the rules in .moka/steering/.",
                           isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) }))
            if model.found.isEmpty {
                SettingsNote("No instruction files found.")
            }
            ForEach(model.found, id: \.path) { f in
                HStack {
                    Text(f.path).font(Font(UI.Font.monoUI(UI.Font.body)))
                    Spacer()
                    Text(f.mode).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.secondaryText))
                }
            }
            ForEach(model.warnings, id: \.self) { w in
                SettingsNote(w, color: UI.Status.warning)
            }
            if let e = model.saveError {
                SettingsNote(e, color: UI.Status.danger)
            }
        }
    }
}
