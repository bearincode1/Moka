import AppKit

extension CodeEditorView {
    /// The editor's own keys under VS Code's shortcuts. They are here too, not only in the menu, for the editors that are
    /// not in a project's window (a SQL console).
    func performVSCodeKey(_ m: NSEvent.ModifierFlags, _ chars: String, _ code: UInt16) -> Bool {
        let up = code == 126, down = code == 125
        switch m {
        case .command:
            switch chars {
            case "/": toggleComment()
            case "d": selectNextOccurrence()
            case "f": performFind()
            case "l": selectLine()
            case "]": shiftLines(selectedRange, outdent: false)
            case "[": shiftLines(selectedRange, outdent: true)
            default: return false
            }
        case [.command, .shift]:
            switch chars {
            case "k": deleteLine()
            case "l": selectAllOccurrences()
            default: return false
            }
        case [.command, .option]:
            switch chars {
            case "f": performFindReplace()
            case "[": foldAtCaret()
            case "]": unfoldAtCaret()
            default: return false
            }
        case .control where chars == "g": showGoToLine()
        case .option where up || down: moveLine(up: up)
        case [.option, .shift] where up || down:
            let at = selectedRange
            duplicateLine()
            if up { selectedRange = at }
        default: return false
        }
        return true
    }

    /// The whole lines of the selection; again, one more.
    func selectLine() {
        let lines = ns.lineRange(for: selectedRange)
        let more = lines == selectedRange && lines.length > 0 ? ns.lineRange(for: NSRange(location: NSMaxRange(lines), length: 0)) : lines
        selectedRange = NSUnionRange(lines, more)
    }
}
