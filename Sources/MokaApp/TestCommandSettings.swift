import Foundation
import MokaCore
import SwiftUI

/// Settings › Recipes › Tests: the command recipes run to test the project (`ProjectSettings.testCommand`), shared with
/// the team through `.moka/project.json`. A command detected from the project is offered, never saved until accepted.
@MainActor
final class TestCommandSettingsModel: ObservableObject {
    /// What a saver throws when its project window has closed: the edit has nowhere to go.
    struct ProjectClosed: Error {}

    static let caption = "Recipes run this in the run's worktree instead of asking an agent to run the tests. "
        + "Empty: the validator agent runs them."

    let projectName: String
    /// `<project>/.moka/project.json`, named in a save error.
    let settingsFile: String
    /// The command detected from the project's files, if any.
    let suggestion: String?
    @Published private(set) var command: String
    @Published private(set) var saveError: String?
    @Published private(set) var projectClosed = false
    var onProjectClosed: (() -> Void)?
    private let save: (String?) throws -> Void

    init(projectName: String, root: String, command: String?, save: @escaping (String?) throws -> Void) {
        self.projectName = projectName
        self.settingsFile = (root as NSString).appendingPathComponent(".moka/project.json")
        self.command = command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.suggestion = TestCommandDetector.suggest(root: root)
        self.save = save
    }

    /// The suggestion while it differs from the command.
    var offeredSuggestion: String? { suggestion == command ? nil : suggestion }

    /// Saves the trimmed command; empty saves none.
    func setCommand(_ text: String) {
        let next = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard next != command, !projectClosed else { return }
        do {
            try save(next.isEmpty ? nil : next)
            command = next
            saveError = nil
        } catch is ProjectClosed {
            projectClosed = true
            onProjectClosed?()
        } catch {
            saveError = "Couldn't save to \(settingsFile): \(error.localizedDescription)"
        }
    }

    func useSuggestion() { if let suggestion { setCommand(suggestion) } }
}

/// The Tests section of Settings › Recipes.
struct TestCommandSection: View {
    let model: TestCommandSettingsModel?

    var body: some View {
        if let model {
            TestCommandRows(model: model)
        } else {
            SettingsSection("Tests") {
                SettingsNote("Open a project to set the command its recipes run to test it.")
            }
        }
    }
}

private struct TestCommandRows: View {
    @ObservedObject var model: TestCommandSettingsModel

    var body: some View {
        SettingsSection("Tests · \(model.projectName)") {
            SettingsRow("Test command", controlWidth: nil) {
                // Saved once, on Return or when the field loses focus.
                FieldText("swift build && swift test", text: Binding(get: { model.command }, set: { model.setCommand($0) }),
                          label: "Test command", commitsOnEnd: true)
                    .frame(width: 320)
            }
            .disabled(model.projectClosed)
            SettingsNote(TestCommandSettingsModel.caption)
            if let suggestion = model.offeredSuggestion {
                HStack(spacing: UI.Space.s) {
                    SettingsNote("Suggested: \(suggestion)")
                    KitButton("Use") { model.useSuggestion() }
                }
            }
            if let e = model.saveError {
                SettingsNote(e, color: UI.Status.danger)
            }
        }
    }
}
