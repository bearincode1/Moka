import Foundation
import MokaCodeReview
import MokaCore
import MokaTasks
import SwiftUI

/// Settings › Review › Pickiness: the project's review level (`ProjectSettings.reviewLevel`), shared with the team
/// through `.moka/project.json`.
@MainActor
final class ReviewLevelSettingsModel: ObservableObject {
    /// What a saver throws when its project window has closed: the edit has nowhere to go.
    struct ProjectClosed: Error {}

    let projectName: String
    /// `<project>/.moka/project.json`, named in a save error.
    let settingsFile: String
    @Published private(set) var level: ReviewLevel
    @Published private(set) var saveError: String?
    @Published private(set) var projectClosed = false
    var onProjectClosed: (() -> Void)?
    private let save: (ReviewLevel) throws -> Void

    init(projectName: String, root: String, level: ReviewLevel, save: @escaping (ReviewLevel) throws -> Void) {
        self.projectName = projectName
        self.settingsFile = (root as NSString).appendingPathComponent(".moka/project.json")
        self.level = level
        self.save = save
    }

    func setLevel(_ next: ReviewLevel) {
        guard next != level, !projectClosed else { return }
        do {
            try save(next)
            level = next
            saveError = nil
        } catch is ProjectClosed {
            projectClosed = true
            onProjectClosed?()
        } catch {
            saveError = "Couldn't save to \(settingsFile): \(error.localizedDescription)"
        }
    }

    /// What each level reports, for the picker's caption.
    static func explanation(_ level: ReviewLevel) -> String {
        switch level {
        case .essential: return "Bugs, security holes, data loss, regressions and the change not doing what it is for."
        case .balanced: return "Essential, plus likely problems: missing error handling, unhandled edge cases, risky assumptions."
        case .thorough: return "Balanced, plus maintainability, test gaps, naming and clarity."
        }
    }
}

/// The Pickiness section of Settings › Review.
struct ReviewLevelSection: View {
    let model: ReviewLevelSettingsModel?

    var body: some View {
        if let model {
            ReviewLevelRows(model: model)
        } else {
            Section("Pickiness") {
                Text("Open a project to set how picky its reviews are.")
                    .font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary)
            }
        }
    }
}

private struct ReviewLevelRows: View {
    @ObservedObject var model: ReviewLevelSettingsModel

    var body: some View {
        Section("Pickiness · \(model.projectName)") {
            Picker("Review level", selection: Binding(get: { model.level }, set: { model.setLevel($0) })) {
                ForEach(ReviewLevel.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .disabled(model.projectClosed)
            Text(ReviewLevelSettingsModel.explanation(model.level) + " Saved in .moka/project.json, so everyone reviewing "
                 + "this project gets the same bar. A review can pick another level when it starts.")
                .font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let e = model.saveError {
                Text(e).font(Font(UI.Font.ui(UI.Font.caption))).foregroundStyle(Color(nsColor: UI.Status.danger)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The ticket a review's brief names, looked up in Jira. The client is asked for on each lookup, so turning Jira on
/// or off for the project takes effect on the next review.
struct JiraReviewTicketSource: ReviewTicketSource {
    let client: @MainActor @Sendable () -> JiraClient?

    func ticket(key: String) async throws -> String? {
        guard let client = await client(), let issue = try await client.issue(key: key) else { return nil }
        return Self.text(issue)
    }

    /// The summary, then the description as plain text.
    static func text(_ issue: JiraIssue) -> String? {
        let summary = issue.fields.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let description = issue.fields.description?.plainText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = [summary, description].filter { !$0.isEmpty }.joined(separator: "\n\n")
        return text.isEmpty ? nil : text
    }
}
