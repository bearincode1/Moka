import AppKit
import MokaCore

private func key(_ code: Int) -> String { String(Character(UnicodeScalar(code)!)) }

extension MainMenu {
    /// Where VS Code's shortcuts are others than PhpStorm's, which the menu is built with. An empty key: none, as its own is
    /// another command's here.
    private static let vscode: [Selector: (key: String, modifiers: NSEvent.ModifierFlags)] = [
        #selector(AppDelegate.openDocument(_:)): ("o", .command),
        #selector(ProjectActions.quickOpenFile(_:)): ("p", .command),
        #selector(ProjectActions.searchEverywhere(_:)): ("p", [.command, .shift]),
        #selector(ProjectActions.quickOpenClass(_:)): ("", []),
        #selector(ProjectActions.quickOpenSymbol(_:)): ("t", .command),
        #selector(ProjectActions.fileStructure(_:)): ("o", [.command, .shift]),
        #selector(ProjectActions.recentLocations(_:)): ("", []),
        #selector(ProjectActions.goToLine(_:)): ("g", .control),
        #selector(ProjectActions.goToDefinition(_:)): (key(NSF12FunctionKey), []),
        #selector(ProjectActions.goToImplementation(_:)): (key(NSF12FunctionKey), .command),
        #selector(ProjectActions.findUsages(_:)): (key(NSF12FunctionKey), .shift),
        #selector(ProjectActions.renameSymbol(_:)): (key(NSF2FunctionKey), []),
        #selector(ProjectActions.navigateBack(_:)): ("-", .control),
        #selector(ProjectActions.navigateForward(_:)): ("-", [.control, .shift]),
        #selector(ProjectActions.editorReplace(_:)): ("f", [.command, .option]),
        #selector(ProjectActions.replaceInProject(_:)): ("h", [.command, .shift]),
        #selector(ProjectActions.duplicateLineAction(_:)): (key(NSDownArrowFunctionKey), [.option, .shift]),
        #selector(ProjectActions.deleteLineAction(_:)): ("k", [.command, .shift]),
        #selector(ProjectActions.moveLineUp(_:)): (key(NSUpArrowFunctionKey), .option),
        #selector(ProjectActions.moveLineDown(_:)): (key(NSDownArrowFunctionKey), .option),
        #selector(ProjectActions.addNextOccurrence(_:)): ("d", .command),
        #selector(ProjectActions.selectAllOccurrencesAction(_:)): ("l", [.command, .shift]),
        #selector(ProjectActions.reformatCode(_:)): ("f", [.option, .shift]),
        #selector(ProjectActions.optimizeImports(_:)): ("o", [.option, .shift]),
        #selector(ProjectActions.showContextActions(_:)): (".", .command),
        #selector(ProjectActions.showParameterInfo(_:)): (" ", [.command, .shift]),
        #selector(ProjectActions.foldAtCaret(_:)): ("[", [.command, .option]),
        #selector(ProjectActions.foldAllRegions(_:)): ("", []),
        #selector(ProjectActions.unfoldAllRegions(_:)): ("", []),
        #selector(ProjectActions.increaseFontSize(_:)): ("+", .command),
        #selector(ProjectActions.decreaseFontSize(_:)): ("-", .command),
        #selector(ProjectActions.toggleSidebar(_:)): ("b", .command),
        #selector(ProjectActions.revealActiveFileInTree(_:)): ("e", [.command, .shift]),
        #selector(ProjectActions.showGitTool(_:)): ("g", [.control, .shift]),
        #selector(ProjectActions.showProblemsTool(_:)): ("m", [.command, .shift]),
        #selector(ProjectActions.showDebugTool(_:)): ("d", [.command, .shift]),
        #selector(ProjectActions.toggleTerminal(_:)): ("`", .control),
        #selector(ProjectActions.newTerminal(_:)): ("`", [.control, .shift]),
        #selector(ProjectActions.openInOtherSplit(_:)): ("\\", .command),
        #selector(ProjectActions.splitRight(_:)): ("\\", [.command, .option]),
        #selector(ProjectActions.debugResume(_:)): (key(NSF5FunctionKey), []),
        #selector(ProjectActions.debugStop(_:)): (key(NSF5FunctionKey), .shift),
        #selector(ProjectActions.toggleBreakpointAtCursor(_:)): (key(NSF9FunctionKey), []),
        #selector(ProjectActions.debugStepOver(_:)): (key(NSF10FunctionKey), []),
        #selector(ProjectActions.debugStepInto(_:)): (key(NSF11FunctionKey), []),
        #selector(ProjectActions.debugStepOut(_:)): (key(NSF11FunctionKey), .shift),
    ]

    private final class Original: NSObject {
        let key: String, modifiers: NSEvent.ModifierFlags
        init(_ i: NSMenuItem) { key = i.keyEquivalent; modifiers = i.keyEquivalentModifierMask }
    }

    /// Gives the menu's commands the shortcuts of a keymap; what the menu was built with is kept to come back to it.
    static func apply(_ keymap: Keymap, to menu: NSMenu) {
        for i in menu.items {
            if let sub = i.submenu { apply(keymap, to: sub); continue }
            guard let action = i.action, let own = vscode[action] else { continue }
            if i.representedObject == nil { i.representedObject = Original(i) }
            let original = i.representedObject as? Original
            i.keyEquivalent = keymap == .vscode ? own.key : original?.key ?? ""
            i.keyEquivalentModifierMask = keymap == .vscode ? own.modifiers : original?.modifiers ?? []
        }
    }

    /// A command's shortcut as it is written ("⇧⌘P"); nil without one.
    static func shortcut(_ action: Selector, in menu: NSMenu? = NSApp?.mainMenu) -> String? {
        for i in menu?.items ?? [] {
            if let sub = i.submenu { if let found = shortcut(action, in: sub) { return found } }
            else if i.action == action { return i.keyEquivalent.isEmpty ? nil : symbols(i) }
        }
        return nil
    }

    static func symbols(_ i: NSMenuItem) -> String {
        guard let c = i.keyEquivalent.unicodeScalars.first else { return "" }
        var s = "", m = i.keyEquivalentModifierMask
        if i.keyEquivalent != i.keyEquivalent.lowercased() { m.insert(.shift) }
        for (flag, sign) in [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")] where m.contains(flag) { s += sign }
        switch Int(c.value) {
        case NSUpArrowFunctionKey: return s + "↑"
        case NSDownArrowFunctionKey: return s + "↓"
        case NSF1FunctionKey...NSF12FunctionKey: return s + "F\(Int(c.value) - NSF1FunctionKey + 1)"
        case 8: return s + "⌫"
        case 13: return s + "↩"
        case 32: return s + "Space"
        default: return s + i.keyEquivalent.uppercased()
        }
    }
}
