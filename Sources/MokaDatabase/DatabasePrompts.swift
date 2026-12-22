import AppKit
import MokaCore

/// Questions the database views ask before something is lost or destroyed, in the app's own dialog.
@MainActor
enum DatabasePrompts {
    enum Answer { case confirm, alternate, cancel }

    struct Question {
        var title: String
        var message: String
        /// Shown in a scrolling mono box: the statements the question is about.
        var details: String?
        var confirm: String
        var alternate: String?
    }

    /// Tests answer here, so no dialog opens.
    static var answerForTesting: ((Question) -> Answer)?

    private static func panel(_ q: Question) -> FormPanel {
        let fields = q.details.map { [FormField.longText(initial: $0, editable: false, mono: true, height: 160)] } ?? []
        return FormPanel(title: q.title, message: q.message, fields: fields, confirm: q.confirm, alternate: q.alternate, width: q.details == nil ? 440 : 600)
    }

    private static func answer(_ r: FormResult?) -> Answer {
        guard let r else { return .cancel }
        return r.alternate ? .alternate : .confirm
    }

    /// Asks in a sheet.
    static func ask(_ q: Question, in window: NSWindow?) async -> Answer {
        if let answerForTesting { return answerForTesting(q) }
        guard window != nil else { return answer(panel(q).runModal()) }
        return await withCheckedContinuation { cont in
            panel(q).begin(for: window) { cont.resume(returning: answer($0)) }
        }
    }

    /// Asks and waits: for closing a window or quitting, which need the answer at once.
    static func askNow(_ q: Question) -> Answer {
        if let answerForTesting { return answerForTesting(q) }
        return answer(panel(q).runModal())
    }

    /// Tests answer here with the values, or nil to give up.
    static var valuesForTesting: (([(name: String, initial: String)]) -> [String]?)?

    /// Asks for a value for each name; nil when the user gives up.
    static func values(title: String, message: String, names: [(name: String, initial: String)], confirm: String, in window: NSWindow?,
                       then done: @escaping ([String]?) -> Void) {
        if let valuesForTesting { return done(valuesForTesting(names)) }
        FormPanel(title: title, message: message, fields: names.map { .text($0.name, initial: $0.initial) }, confirm: confirm)
            .begin(for: window) { done($0?.values) }
    }

    /// Tells the user something in the app's own dialog.
    static func tell(_ title: String, _ message: String, in window: NSWindow?) {
        if let toldForTesting { toldForTesting(title, message); return }
        FormPanel(title: title, message: message, fields: [], confirm: "OK", cancel: nil).begin(for: window) { _ in }
    }
    static var toldForTesting: ((String, String) -> Void)?
}
