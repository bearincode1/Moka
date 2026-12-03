import AppKit
import IDEmCore

// MARK: - Code Review plugin (per-project integration)

extension ProjectWindowController {
    static func codeReviewEnabled(settings: AppSettings, projectSettings: ProjectSettings) -> Bool {
        settings.isEnabled(.codeReview) && !projectSettings.disabledPlugins.contains(.codeReview)
    }

    var codeReviewEnabled: Bool { Self.codeReviewEnabled(settings: settings, projectSettings: projectSettings) }

    /// `<AppSupport>/IDEm/projects/<project-id>-reviews/`
    var reviewStoreDirectory: URL {
        AppEnvironment.shared.store.baseURL
            .appendingPathComponent("projects/\(project.id.uuidString)-reviews", isDirectory: true)
    }

    /// nil = not a review action; otherwise whether the menu item is enabled.
    func reviewMenuEnabled(_ action: Selector?) -> Bool? {
        switch action {
        case #selector(showReviewTool(_:)): return codeReviewEnabled
        default: return nil
        }
    }

    /// Plugin toggled in Settings, and called once when the window is set up.
    func codeReviewSettingsChanged() {
        if !codeReviewEnabled {
            reviewPanel?.cancelReview()
            if leftTool == .review { showTool(.project) }
            reviewPanel = nil
        }
        leftStripe.setHidden(.review, !codeReviewEnabled)
    }
}
