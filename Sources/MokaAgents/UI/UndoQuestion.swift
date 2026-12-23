import AppKit
import MokaCore

/// What is asked before a turn is undone or redone. There is a question only when the user has something to decide or
/// may not expect what happens: otherwise the turn goes back at once, as it can be redone.
struct UndoQuestion: Equatable {
    enum Answer { case rest, all }

    let title: String
    let text: String
    /// The answers' titles, then Cancel.
    let buttons: [String]
    let answers: [Answer]

    init?(undone: Bool, inPlace: Bool, files: Int, changedSince: [String], left: [String], commits: CheckoutMarks.Commits) {
        guard files > 0 || !changedSince.isEmpty,
              !changedSince.isEmpty || (!undone && (inPlace || !left.isEmpty || commits == .stay)) else { return nil }
        let verb = undone ? "Redo" : "Undo", then = undone ? "after" : "before"
        title = undone ? "Redo the turn?" : "Undo the last turn?"
        var lines: [String] = []
        if files > 0 {
            lines.append(files == 1 ? "1 file goes back to how it was \(then) the turn." : "\(files) files go back to how they were \(then) the turn.")
            if inPlace, !undone { lines.append("This session works in your project folder, so edits you made to them while the agent worked go back too.") }
        }
        if !changedSince.isEmpty { lines.append(TurnUndo.list(changedSince) + " changed after " + (undone ? "the undo." : "it.")) }
        if !undone {
            if !left.isEmpty { lines.append(TurnUndo.left(left)) }
            if commits == .stay { lines.append("The commits on the branch stay, so the difference shows as uncommitted changes.") }
            lines.append("You can redo it until the agent changes files again.")
        }
        text = lines.joined(separator: "\n\n")
        if changedSince.isEmpty { buttons = [verb, "Cancel"]; answers = [.rest] }
        else if files == 0 { buttons = [verb + " Anyway", "Cancel"]; answers = [.all] }
        else { buttons = [verb + " the Rest", verb + " All", "Cancel"]; answers = [.rest, .all] }
    }

    /// nil when the user cancels.
    @MainActor func ask(on window: NSWindow?) async -> Answer? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        for b in buttons { alert.addButton(withTitle: b) }
        return await withCheckedContinuation { done in
            alert.beginInStyle(for: window) { response in
                let i = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                done.resume(returning: answers.indices.contains(i) ? answers[i] : nil)
            }
        }
    }
}
