import Foundation

/// The last turn that changed files, with the files as they were before and after it: it can be undone, and redone.
struct TurnUndo: Codable, Equatable, Sendable {
    /// Names the folder its files are stored in.
    var id = UUID()
    /// Which of the user's messages it answers, counted from 1.
    var message: Int
    var before: FilesMark
    /// nil while the turn runs, and after Moka quit during it.
    var after: FilesMark?
    /// What the turn changed.
    var files: [TurnFile] = []
    var undone = false
    /// What the agent knows of `undone`: it hears of a change with the next message.
    var toldUndone = false

    /// What the next message tells the agent first; nil when it knows how the files are.
    var news: String? {
        guard undone != toldUndone else { return nil }
        return undone
            ? "The user undid your last turn that changed files: Moka put the project's files back as they were before it. Read a file "
                + "again before you rely on what you remember of it, and do not redo that work unless the user asks for it."
            : "The user took back the undo you were told of: the project's files are again as that turn of yours left them."
    }

    /// The line in the transcript about an undo or a redo.
    static func note(undone: Bool, _ outcome: CheckoutMarks.Outcome) -> String {
        let n = outcome.files.count
        var lines = ["Turn \(undone ? "undone" : "redone").",
                     (n == 1 ? "1 file is as it was" : "\(n) files are as they were") + (undone ? " before it." : " after it.")]
        switch outcome.commits {
        case .none: break
        case .moved(0): lines.append("The branch is back where it was.")
        case .moved(let count): lines.append(count == 1 ? "1 commit came off the branch." : "\(count) commits came off the branch.")
        case .stay: lines.append("The commits on the branch stay.")
        }
        if !outcome.kept.isEmpty { lines.append(list(outcome.kept) + " changed since and " + (outcome.kept.count == 1 ? "was" : "were") + " kept.") }
        if !outcome.left.isEmpty { lines.append(left(outcome.left)) }
        return lines.joined(separator: " ")
    }

    static func left(_ paths: [String]) -> String {
        "Moka has no copy of \(list(paths)), which " + (paths.count == 1 ? "stays as it is." : "stay as they are.")
    }

    /// "a.php, b.php and 3 more".
    static func list(_ paths: [String]) -> String {
        let shown = paths.count > 4 ? Array(paths.prefix(3)) + ["\(paths.count - 3) more"] : paths
        return shown.count < 2 ? shown.joined() : shown.dropLast().joined(separator: ", ") + " and " + shown.last!
    }
}

/// What is stored of a session's undo.
struct SavedUndo: Codable, Equatable {
    /// The turn that can be undone.
    var last: TurnUndo?
    /// The turn that runs.
    var running: TurnUndo?
}
