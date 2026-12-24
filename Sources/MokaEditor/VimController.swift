import AppKit
import Carbon.HIToolbox
import MokaCore

/// Vim's modes and keys over one editor. Keys arrive as in Vim's own notation: "d", "<Esc>", "<C-d>". A command's keys are
/// gathered in `pending` and read from the start each time: until it is whole, nothing happens.
@MainActor final class VimController {
    enum Mode { case normal, insert, visual, visualLine }
    struct Register { var text: String, linewise: Bool }

    unowned let editor: CodeEditorView
    private(set) var mode = Mode.normal { didSet { if mode != oldValue { modeChanged() } } }
    /// The character the caret is on; in visual mode the end of the selection that moves.
    private(set) var head = 0
    private var anchor = 0
    private(set) var pending: [String] = []
    /// What went wrong, or how it went, until the next key.
    private(set) var message: String?
    /// Sends one of the app's commands down the responder chain.
    var perform: (Selector) -> Bool = { NSApp.sendAction($0, to: nil, from: nil) }

    // Shared by all editors, as in Vim.
    private static var registers: [Character: Register] = [:]
    private static var search: (regex: NSRegularExpression, forward: Bool)?
    private static var find: (key: String, char: String)?
    private static var macros: [Character: [String]] = [:]

    private var isMoving = false
    private var wantedColumn: Int?
    private var marks: [Character: Int] = [:]
    private var lastVisual: (anchor: Int, head: Int, mode: Mode)?
    private var recording: (name: Character, keys: [String])?
    private var lastMacro: Character?
    private var feeding = 0

    /// The command `.` does again: its keys, what was typed after it, and how much a visual one took.
    private struct Change { var keys: [String], count: Int?, typed: String? = nil, span: (lines: Int, chars: Int, linewise: Bool)? = nil }
    private var lastChange: Change?
    private var inserting: (range: NSRange, times: Int, before: Int)?
    /// The text (its hash) after an insert to the one before it, so that one `u` takes back all of it.
    private var undoTo: [Int: Int] = [:], redoTo: [Int: Int] = [:]

    init(_ editor: CodeEditorView) {
        self.editor = editor
        head = editor.selectedRange.location
        modeChanged()
    }

    private var t: VimText { VimText(s: editor.ns) }
    private var view: EditorTextView { editor.editorTextView }
    var isVisual: Bool { mode == .visual || mode == .visualLine }

    var status: String {
        let name = [Mode.normal: "NORMAL", .insert: "INSERT", .visual: "VISUAL", .visualLine: "V-LINE"][mode]!
        return name + (recording.map { "  @\($0.name)" } ?? "") + (pending.isEmpty ? "" : "  " + pending.joined())
    }

    // MARK: Keys

    /// The key of an event as Vim writes it; nil for one with ⌘.
    static func key(_ e: NSEvent) -> String? {
        let m = e.modifierFlags.intersection([.command, .control, .option, .shift])
        guard !m.contains(.command) else { return nil }
        let named: [UInt16: String] = [53: "<Esc>", 36: "<CR>", 76: "<CR>", 51: "<BS>", 117: "<Del>", 48: "<Tab>", 123: "<Left>", 124: "<Right>", 125: "<Down>",
                                       126: "<Up>", 115: "<Home>", 119: "<End>", 116: "<PageUp>", 121: "<PageDown>"]
        if let name = named[e.keyCode] { return m.subtracting(.shift).isEmpty ? name : nil }
        if m.contains(.control) { return m == .control ? e.charactersIgnoringModifiers.map { "<C-\($0.lowercased())>" } : nil }
        if let c = e.characters, !c.isEmpty { return c.unicodeScalars.first.map { $0.value >= 32 && !(0xF700...0xF8FF).contains($0.value) } == true ? c : nil }
        return deadKey(e)
    }

    /// `^` and `` ` `` wait for a letter to go over on many keyboards. Here they are commands: the sign itself, at once.
    private static func deadKey(_ e: NSEvent) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var state: UInt32 = 0, count = 0, chars = [UniChar](repeating: 0, count: 4)
        let modifiers = (e.modifierFlags.contains(.shift) ? shiftKey : 0) | (e.modifierFlags.contains(.option) ? optionKey : 0)
        let ok = data.withUnsafeBytes {
            UCKeyTranslate($0.bindMemory(to: UCKeyboardLayout.self).baseAddress!, e.keyCode, UInt16(kUCKeyActionDown), UInt32(modifiers >> 8) & 0xFF,
                           UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &state, 4, &count, &chars)
        }
        return ok == noErr && count > 0 ? String(utf16CodeUnits: chars, count: count) : nil
    }

    /// ⌃ keys that are commands here; the others stay with the menu.
    private static let control: Set<String> = Set("dufbeyroivwaxc[".map { "<C-\($0)>" })

    /// True when the key was a command and is not to be typed.
    func take(_ event: NSEvent) -> Bool {
        guard !editor.hasExtraCarets, !view.hasMarkedText(), let key = Self.key(event) else { return false }
        if key.hasPrefix("<C-"), !Self.control.contains(key), pending.isEmpty { return false }
        return take(key)
    }

    @discardableResult
    func take(_ key: String) -> Bool {
        if feeding == 0 { recording?.keys.append(key) }
        message = nil
        if mode == .insert {
            switch key {
            case "<Esc>", "<C-[>", "<C-c>": leaveInsert()
            case "<C-w>":
                let at = editor.selectedRange.location, start = max(t.lineStart(at), t.wordBack(at, false))
                if at > start { editor.replace(NSRange(location: start, length: at - start), with: "", selection: NSRange(location: start, length: 0)) }
            default: return false
            }
            return true
        }
        if ["<Esc>", "<C-[>", "<C-c>"].contains(key) {
            if pending.isEmpty, isVisual { leaveVisual() }
            pending = []
            show(); return true
        }
        pending.append(key)
        run()
        return true
    }

    private enum Stop: Error { case more, wrong, prompt(String) }

    private struct Reader {
        let keys: [String]
        var at = 0
        var peek: String? { at < keys.count ? keys[at] : nil }
        mutating func next() throws -> String {
            guard at < keys.count else { throw Stop.more }
            at += 1
            return keys[at - 1]
        }
        mutating func count() -> Int? {
            var n: Int?
            while let k = peek, k.count == 1, let d = k.first?.wholeNumberValue, k.first!.isASCII, d > 0 || n != nil { n = min(99_999, (n ?? 0) * 10 + d); at += 1 }
            return n
        }
        /// A command's name, with the second key of those that have two.
        mutating func name() throws -> String {
            let k = try next()
            return ["g", "z", "Z", "<C-w>"].contains(k) ? k + (try next()) : k
        }
    }

    private func run() {
        let before = pending
        do { try command(before); pending = [] }
        catch Stop.more {}
        catch Stop.prompt(let sign) { if feeding == 0 { editor.askVim(sign, initial: sign == ":" && isVisual ? "'<,'>" : "") } }
        catch { pending = []; if feeding == 0 { NSSound.beep() } }
        show()
    }

    /// What was typed after `:` `/` or `?`; nil when it was given up.
    func answer(_ text: String?) {
        guard let text else { pending = []; show(); return }
        if feeding == 0 { recording?.keys.append(text) }
        pending.append(text)
        run()
    }

    /// Does what the keys would, written as in a mapping: "cwnew<Esc>".
    func feed(_ keys: String) {
        var out: [String] = [], rest = keys[...], prompt: String?
        while let c = rest.first {
            var key = String(c)
            if c == "<", let end = rest.firstIndex(of: ">"), rest[rest.index(after: rest.startIndex)..<end].allSatisfy({ $0.isLetter || "-[".contains($0) }),
               rest.index(after: rest.startIndex) < end { key = String(rest[...end]) }
            rest = rest.dropFirst(key.count)
            if prompt != nil { if key == "<CR>" { feed([prompt!]); prompt = nil } else { prompt! += key }; continue }
            out = [key]
            feed(out)
            if mode != .insert, let last = pending.last, isPrompt(last) { prompt = last == ":" && isVisual ? "'<,'>" : "" }
        }
    }
    private func isPrompt(_ key: String) -> Bool {
        guard [":", "/", "?"].contains(key) else { return false }
        do { try command(pending, dry: true) } catch Stop.prompt { return true } catch {}
        return false
    }

    private func feed(_ keys: [String]) {
        guard feeding < 50 else { return }
        feeding += 1
        defer { feeding -= 1 }
        for key in keys {
            if key.count > 1 && !key.hasPrefix("<") || key.isEmpty || pending.last.map(isPrompt) == true { answer(key); continue }
            if feeding == 1 { recording?.keys.append(key) }
            if take(key) { continue }
            switch key {
            case "<CR>": view.insertNewline(nil)
            case "<BS>": view.deleteBackward(nil)
            case "<Tab>": view.insertTab(nil)
            default: if key.count == 1 { view.insertText(key, replacementRange: NSRange(location: NSNotFound, length: 0)) }
            }
        }
    }

    // MARK: Commands

    private func command(_ keys: [String], dry: Bool = false) throws {
        var r = Reader(keys: keys), register: Character?
        let first = r.count()
        if r.peek == "\"" { _ = try r.next(); register = try r.next().first }
        let count = r.count() ?? first
        let start = r.at, name = try r.name()
        if [":", "/", "?"].contains(name), r.peek == nil { throw Stop.prompt(name) }
        if !dry, NSMaxRange(editor.selectedRange) <= t.length, !isVisual { head = t.onCharacter(editor.selectedRange.location) }
        if name == ":" { let line = try r.next(); if !dry { colon(line) }; return }
        let change = Change(keys: Array(keys[start...]), count: count, typed: nil, span: nil)

        if let op = Self.operators[name] {
            if isVisual { if !dry { visual(op, register, count ?? 1, change) }; return }
            let more = r.count(), n = more.map { $0 * (count ?? 1) } ?? count
            let at = r.at, target = try r.name()
            if target == name || target == String(name.suffix(1)) && name.count == 2 || name == "gc" && target == "c" {
                if dry { return }
                let end = line(from: t.lineStart(head), (n ?? 1) - 1)
                return try apply(op, NSRange(location: t.lineStart(head), length: t.nextLine(end) - t.lineStart(head)), linewise: true, register, change)
            }
            if target == "i" || target == "a" {
                guard let object = t.object(Character(try r.next()), around: head, all: target == "a") else { throw Stop.wrong }
                if dry { return }
                return try apply(op, object.range, linewise: object.linewise, register, change)
            }
            r.at = at
            guard let m = try motion(try r.name(), &r, n, op: name) else { throw Stop.wrong }
            if dry { return }
            var (range, linewise) = extent(from: head, m)
            if ["w", "W"].contains(target), !linewise {
                // The last word of a line goes without the line break after it.
                var k = NSMaxRange(range)
                while k > range.location, t.kind(k - 1, true) == 0 { k -= 1 }
                let end = t.lineEnd(max(range.location, k - 1))
                if NSMaxRange(range) > end { range.length = max(0, end - range.location) }
            }
            if name == "y", linewise, m.to >= head { return yank(range, true, register) }
            return try apply(op, range, linewise: linewise, register, change)
        }
        if let m = try motion(name, &r, count, op: nil) {
            if dry { return }
            if m.jumps { jumped() }
            wantedColumn = m.column
            moveTo(m.to, center: m.jumps)
            return
        }
        if isVisual, name == "i" || name == "a" {
            guard let object = t.object(Character(try r.next()), around: head, all: name == "a"), object.range.length > 0 else { throw Stop.wrong }
            if dry { return }
            if object.linewise { mode = .visualLine }
            anchor = object.range.location
            return moveTo(NSMaxRange(object.range) - 1)
        }
        if dry { return }
        try other(name, &r, count, register, change)
    }

    private enum Operator { case delete, change, yank, shift(Bool), letters((String) -> String), comment }
    private static let operators: [String: Operator] = [
        "d": .delete, "c": .change, "y": .yank, ">": .shift(false), "<": .shift(true), "gc": .comment, "gu": .letters { $0.lowercased() },
        "gU": .letters { $0.uppercased() }, "g~": .letters(swapped),
    ]
    private static func swapped(_ s: String) -> String { s.map { $0.isUppercase ? $0.lowercased() : $0.uppercased() }.joined() }

    private func other(_ name: String, _ r: inout Reader, _ count: Int?, _ register: Character?, _ change: Change) throws {
        let n = count ?? 1
        if isVisual {
            switch name {
            case "x", "X", "<Del>", "<BS>": return visual(.delete, register, 1, change)
            case "s", "S", "C", "R": if name != "s" { mode = .visualLine }; return visual(.change, register, 1, change)
            case "D": mode = .visualLine; return visual(.delete, register, 1, change)
            case "Y": mode = .visualLine; return visual(.yank, register, 1, change)
            case "u": return visual(.letters { $0.lowercased() }, register, 1, change)
            case "U": return visual(.letters { $0.uppercased() }, register, 1, change)
            case "~": return visual(.letters(Self.swapped), register, 1, change)
            case "r": let c = try character(&r); return visual(.letters { String($0.map { $0.isNewline ? $0 : c }) }, register, 1, change)
            case "o", "O": swap(&anchor, &head); return moveTo(head)
            case "J":
                let s = selection(); leaveVisual(); head = s.location
                return join(max(1, editor.lineTable.line(of: max(s.location, NSMaxRange(s) - 1)) - editor.lineTable.line(of: s.location)), change)
            case "p", "P":
                guard let put = read(register) else { throw Stop.wrong }
                let linewise = mode == .visualLine, s = selection(); leaveVisual()
                write(s, linewise, nil)
                var text = put.text
                if linewise, !text.hasSuffix("\n"), t.char(NSMaxRange(s) - 1) == 10 { text += "\n" }
                if put.linewise, !linewise { text = "\n" + text }
                editor.replace(s, with: text)
                return moveTo(linewise || put.linewise ? t.firstNonBlank(s.location + (linewise ? 0 : 1)) : t.before(s.location + (text as NSString).length))
            case "v": if mode == .visual { leaveVisual() } else { mode = .visual; moveTo(head) }; return
            case "V": if mode == .visualLine { leaveVisual() } else { mode = .visualLine; moveTo(head) }; return
            default: break
            }
        }
        let end = t.lineEnd(head)
        switch name {
        case "v", "V": anchor = head; mode = name == "v" ? .visual : .visualLine; moveTo(head)
        case "gv": guard let v = lastVisual else { throw Stop.wrong }; anchor = min(v.anchor, t.length); mode = v.mode; moveTo(v.head)
        case "<C-v>": message = "No block selection: ⌥-click or ⌥-drag adds carets"
        case "i", "<Insert>": insert(at: head, n, change)
        case "I": insert(at: t.firstNonBlank(head), n, change)
        case "a": insert(at: head < end ? t.after(head) : head, n, change)
        case "A": insert(at: end, n, change)
        case "gi": insert(at: min(marks["^"] ?? head, t.length), n, change)
        case "o", "O":
            guard view.isEditable else { throw Stop.wrong }
            let before = editor.text.hashValue
            if name == "o" { place(end); _ = editor.handleNewline() }
            else {
                let start = t.lineStart(head), indent = t.s.substring(with: NSRange(location: start, length: t.firstNonBlank(head) - start))
                editor.replace(NSRange(location: start, length: 0), with: indent + "\n", selection: NSRange(location: start + (indent as NSString).length, length: 0))
            }
            insert(at: editor.selectedRange.location, 1, change, before: before)
        case "x", "<Del>": try apply(.delete, NSRange(location: head, length: steps(n) - head), linewise: false, register, change)
        case "X":
            let from = max(t.lineStart(head), head - n)
            try apply(.delete, NSRange(location: from, length: head - from), linewise: false, register, change)
        case "s": try apply(.change, NSRange(location: head, length: steps(n) - head), linewise: false, register, change)
        case "S": try apply(.change, NSRange(location: t.lineStart(head), length: t.nextLine(line(from: head, n - 1)) - t.lineStart(head)), linewise: true, register, change)
        case "D", "C": try apply(name == "D" ? .delete : .change, NSRange(location: head, length: t.lineEnd(line(from: head, n - 1)) - head), linewise: false, register, change)
        case "Y": let s = t.lineStart(head); yank(NSRange(location: s, length: t.nextLine(line(from: head, n - 1)) - s), true, register)
        case "r":
            let c = try r.next(), to = steps(n)
            guard c == "<CR>" || c.count == 1, t.s.substring(with: NSRange(location: head, length: to - head)).count == n else { throw Stop.wrong }
            let text = c == "<CR>" ? "\n" : String(repeating: c, count: n), at = head
            editor.replace(NSRange(location: at, length: to - at), with: text)
            changed(change)
            moveTo(c == "<CR>" ? at + 1 : t.before(at + (text as NSString).length))
        case "~":
            let to = steps(n), range = NSRange(location: head, length: to - head)
            guard range.length > 0 else { throw Stop.wrong }
            editor.replace(range, with: Self.swapped(t.s.substring(with: range)))
            changed(change); moveTo(to)
        case "J", "gJ": join(max(1, n - 1), change, spaced: name == "J")
        case "p", "P": try put(register, n, after: name == "p", change)
        case "<C-a>", "<C-x>": try add(name == "<C-a>" ? n : -n, change)
        case "u": history(undo: true, n)
        case "<C-r>": history(undo: false, n)
        case ".": try again(count)
        case "q":
            if let done = recording { Self.macros[done.name] = Array(done.keys.dropLast()); recording = nil; return }
            recording = (Character(try r.next()), [])
        case "@":
            let c = Character(try r.next())
            guard let macro = c == "@" ? lastMacro : c, let keys = Self.macros[macro] else { throw Stop.wrong }
            lastMacro = macro
            pending = []
            for _ in 0..<min(n, 1000) { feed(keys) }
        case "m": marks[Character(try r.next())] = head
        case "zz", "z.": editor.centerOn(head)
        case "zt", "z<CR>", "zb": scroll(toShow: name == "zb" ? .bottom : .top)
        case "za": editor.toggleFoldAtCaret()
        case "zc": editor.foldAtCaret()
        case "zo": _ = editor.unfoldAtCaret()
        case "zM": editor.foldAll()
        case "zR": editor.unfoldAll()
        case "<C-e>", "<C-y>": scroll(lines: name == "<C-e>" ? n : -n)
        case "gd": jumped(); send("goToDefinition:")
        case "gD", "gI": jumped(); send("goToImplementation:")
        case "gr": send("findUsages:")
        case "gt": send("nextTab:")
        case "gT": send("previousTab:")
        case "<C-o>": send("navigateBack:")
        case "<C-i>", "<Tab>": send("navigateForward:")
        case "ZZ": send("saveDocument:"); send("closeTab:")
        case "ZQ": send("closeTab:")
        case "<C-w>w", "<C-w>h", "<C-w>j", "<C-w>k", "<C-w>l", "<C-w><C-w>": send("focusOtherSplit:")
        case "<C-w>v": send("openInOtherSplit:")
        case "<C-w>s": send("openInSplitDown:")
        case "<C-w>c", "<C-w>q": send("closeTab:")
        case "<C-w>o": send("unsplit:")
        default: throw Stop.wrong
        }
    }

    private func send(_ action: String) { if !perform(NSSelectorFromString(action)) { message = "Not possible here" } }

    private func character(_ r: inout Reader) throws -> Character {
        let k = try r.next()
        guard k.count == 1 else { throw Stop.wrong }
        return Character(k)
    }

    /// `n` characters on, within the line.
    private func steps(_ n: Int) -> Int {
        let end = t.lineEnd(head)
        var k = head
        for _ in 0..<n where k < end { k = t.after(k) }
        return min(k, end)
    }

    // MARK: Motions

    private struct Motion {
        enum Kind { case exclusive, inclusive, linewise }
        var to: Int, kind = Kind.exclusive, column: Int? = nil, jumps = false
    }

    private func motion(_ name: String, _ r: inout Reader, _ count: Int?, op: String?) throws -> Motion? {
        let n = count ?? 1
        func times(_ step: (Int) -> Int) -> Int { var k = head; for _ in 0..<n { let to = step(k); if to == k { break }; k = to }; return k }
        func vertical(_ by: Int) throws -> Motion {
            let to = line(from: head, by)
            guard to != t.lineStart(head) || by == 0 else { throw Stop.wrong }
            let column = wantedColumn ?? head - t.lineStart(head)
            return Motion(to: column == .max ? t.lineEnd(to) : min(to + column, t.lineEnd(to)), kind: .linewise, column: column)
        }
        func firstOf(_ line: Int) -> Motion { Motion(to: t.firstNonBlank(line), kind: .linewise) }
        switch name {
        case "h", "<Left>", "<BS>": return Motion(to: times { $0 > t.lineStart($0) ? t.before($0) : $0 })
        case "l", "<Right>", " ":
            let end = t.lineEnd(head), last = op != nil || isVisual ? end : max(t.lineStart(head), t.before(end))
            return Motion(to: min(times(t.after), max(head, last)))
        case "j", "<Down>", "gj": return try vertical(n)
        case "k", "<Up>", "gk": return try vertical(-n)
        case "+", "<CR>": return firstOf(line(from: head, n))
        case "-": return firstOf(line(from: head, -n))
        case "_": return firstOf(line(from: head, n - 1))
        case "0", "<Home>": return Motion(to: t.lineStart(head))
        case "^": return Motion(to: t.firstNonBlank(head))
        case "|": return Motion(to: min(t.lineStart(head) + n - 1, t.lineEnd(head)))
        case "$", "<End>":
            let l = t.lineEnd(line(from: head, n - 1))
            return Motion(to: op == nil ? t.onCharacter(l) : l, column: .max)
        case "g_":
            var k = t.lineEnd(line(from: head, n - 1))
            while k > t.lineStart(k), t.isBlank(t.char(k - 1)) { k -= 1 }
            return Motion(to: t.before(k), kind: .inclusive)
        case "w", "W":
            let big = name == "W"
            if op == "c", t.kind(head, big) != 0 {   // as `ce`, but never past a word of one letter
                var k = head
                while t.kind(k + 1, big) == t.kind(k, big), k + 1 < t.length { k += 1 }
                for _ in 1..<max(1, n) { k = t.wordEnd(k, big) }
                return Motion(to: k, kind: .inclusive)
            }
            return Motion(to: times { t.wordForward($0, big) })
        case "b", "B": return Motion(to: times { t.wordBack($0, name == "B") })
        case "e", "E": return Motion(to: times { t.wordEnd($0, name == "E") }, kind: .inclusive)
        case "ge", "gE": return Motion(to: times { t.wordEndBack($0, name == "gE") }, kind: .inclusive)
        case "G", "gg":
            let line = count.map { $0 - 1 } ?? (name == "G" ? editor.lineCount - 1 : 0)
            var m = firstOf(editor.lineTable.lineStart(line)); m.jumps = true
            return m
        case "}", "{": return Motion(to: times { t.paragraph($0, forward: name == "}") }, jumps: true)
        case "%":
            guard let to = t.matching(head) else { throw Stop.wrong }
            return Motion(to: to, kind: .inclusive, jumps: true)
        case "f", "F", "t", "T":
            let c = try r.next()
            Self.find = (name, c)
            return try found(name, c, n, repeated: false)
        case ";", ",":
            guard let f = Self.find else { throw Stop.wrong }
            let flipped = f.key == f.key.lowercased() ? f.key.uppercased() : f.key.lowercased()
            return try found(name == ";" ? f.key : flipped, f.char, n, repeated: true)
        case "H", "M", "L":
            let lines = shownLines()
            return Motion(to: t.firstNonBlank(editor.lineTable.lineStart(name == "H" ? min(lines.upperBound, lines.lowerBound + n - 1)
                : name == "L" ? max(lines.lowerBound, lines.upperBound - n + 1) : (lines.lowerBound + lines.upperBound) / 2)), kind: .linewise)
        case "<C-d>", "<C-u>", "<C-f>", "<C-b>", "<PageDown>", "<PageUp>":
            let lines = shownLines(), page = max(1, lines.count - 2), half = max(1, count ?? page / 2)
            let by = ["<C-d>": half, "<C-u>": -half, "<C-f>": page * n, "<PageDown>": page * n][name] ?? -page * n
            if op == nil { scroll(lines: by) }
            return try vertical(by)
        case "'", "`":
            let c = Character(try r.next())
            guard let at = mark(c) else { throw Stop.wrong }
            return Motion(to: name == "'" ? t.firstNonBlank(at) : at, kind: name == "'" ? .linewise : .exclusive, jumps: true)
        case "/", "?":
            guard r.peek != nil else { throw Stop.prompt(name) }
            let text = try r.next()
            if !text.isEmpty {
                guard let re = VimText.regex(text, ignoreCase: text == text.lowercased()) else { message = "Not a pattern: \(text)"; throw Stop.wrong }
                Self.search = (re, name == "/")
            }
            return try searched(n, name == "/")
        case "n", "N":
            guard let s = Self.search else { throw Stop.wrong }
            return try searched(n, s.forward == (name == "n"))
        case "*", "#", "g*", "g#":
            var k = head
            while k < t.lineEnd(head), t.kind(k, false) != 1 { k += 1 }
            guard t.kind(k, false) == 1, let word = t.object("w", around: k, all: false)?.range else { throw Stop.wrong }
            let whole = name.count == 1, text = NSRegularExpression.escapedPattern(for: t.s.substring(with: word))
            guard let re = try? NSRegularExpression(pattern: whole ? #"(?<!\w)"# + text + #"(?!\w)"# : text) else { throw Stop.wrong }
            Self.search = (re, name.hasSuffix("*"))
            return try searched(n, name.hasSuffix("*"), from: word.location)
        default: return nil
        }
    }

    private func found(_ key: String, _ c: String, _ n: Int, repeated: Bool) throws -> Motion {
        let forward = key == key.lowercased(), till = key.lowercased() == "t"
        let start = t.lineStart(head), end = t.lineEnd(head)
        var k = head, left = n
        if till, repeated { k += forward ? 1 : -1 }
        while left > 0 {
            k = forward ? t.after(k) : t.before(k)
            guard forward ? k < end : k >= start, k != head || !forward else { throw Stop.wrong }
            if t.s.substring(with: t.s.rangeOfComposedCharacterSequence(at: k)) == c { left -= 1 } else if !forward, k == start { throw Stop.wrong }
        }
        return Motion(to: till ? (forward ? t.before(k) : t.after(k)) : k, kind: forward ? .inclusive : .exclusive)
    }

    private func searched(_ n: Int, _ forward: Bool, from: Int? = nil) throws -> Motion {
        guard let re = Self.search?.regex else { throw Stop.wrong }
        var at = from ?? head
        for _ in 0..<n {
            guard let next = match(re, from: at, forward) else {
                message = "Not found"
                throw Stop.wrong
            }
            if forward ? next.location <= at : next.location >= at { message = forward ? "From the top again" : "From the bottom again" }
            at = next.location
        }
        return Motion(to: at, jumps: true)
    }

    private func match(_ re: NSRegularExpression, from: Int, _ forward: Bool) -> NSRange? {
        let s = editor.text, whole = NSRange(location: 0, length: t.length)
        func first(_ a: Int, _ b: Int) -> NSRange? {
            a > b ? nil : re.firstMatch(in: s, options: [.withoutAnchoringBounds, .withTransparentBounds], range: NSRange(location: a, length: b - a))?.range
        }
        if forward { return first(min(t.length, t.after(from)), t.length) ?? first(0, t.length) }
        var last: NSRange?, before: NSRange?
        re.enumerateMatches(in: s, range: whole) { m, _, _ in
            guard let m else { return }
            last = m.range
            if m.range.location < from { before = m.range }
        }
        return before ?? last
    }

    /// The start of the line `by` lines away, where a folded block counts as one.
    private func line(from place: Int, _ by: Int) -> Int {
        let table = editor.lineTable, step = by < 0 ? -1 : 1
        var l = table.line(of: place)
        for _ in 0..<abs(by) {
            var next = l + step
            while next >= 0, next < table.lineCount, isFolded(next) { next += step }
            guard next >= 0, next < table.lineCount else { break }
            l = next
        }
        return table.lineStart(l)
    }
    private func isFolded(_ line: Int) -> Bool {
        let start = editor.lineTable.lineStart(line)
        return editor.foldIndex(containing: start).map { editor.folds[$0].start < start } ?? false
    }

    private func mark(_ c: Character) -> Int? {
        switch c {
        case "<": return lastVisual.map { min($0.anchor, $0.head) }
        case ">": return lastVisual.map { max($0.anchor, $0.head) }
        case "`": return marks["'"]
        default: return marks[c]
        }
    }

    private func jumped() {
        marks["'"] = head
        editor.delegate?.editorWillJump(editor)
    }

    /// What a motion covers for an operator.
    private func extent(from: Int, _ m: Motion) -> (NSRange, Bool) {
        var a = min(from, m.to), b = max(from, m.to)
        if m.kind == .linewise { return (NSRange(location: t.lineStart(a), length: t.nextLine(b) - t.lineStart(a)), true) }
        if m.kind == .inclusive { b = t.after(b) } else if m.jumps, b > t.lineStart(a), b == t.lineStart(b), t.lineStart(a) != b {
            // Up to the start of a line: to the end of the one before, whole lines when it began at the start of one.
            if a <= t.firstNonBlank(a) { a = t.lineStart(a); return (NSRange(location: a, length: b - a), true) }
            b = t.lineEnd(b - 1)
        }
        return (NSRange(location: a, length: max(0, b - a)), false)
    }

    // MARK: Moving the caret

    private func place(_ i: Int) {
        isMoving = true
        editor.selectedRange = NSRange(location: min(max(0, i), t.length), length: 0)
        isMoving = false
    }

    private func selection() -> NSRange {
        let a = min(anchor, head), b = min(max(anchor, head), t.length)
        if mode == .visualLine { return NSRange(location: t.lineStart(a), length: t.nextLine(b) - t.lineStart(a)) }
        return NSRange(location: a, length: t.after(b) - a)
    }

    private func moveTo(_ i: Int, center: Bool = false) {
        head = isVisual ? min(max(0, i), max(0, t.length)) : t.onCharacter(i)
        isMoving = true
        view.setSelectedRange(isVisual ? selection() : NSRange(location: head, length: 0))
        isMoving = false
        let shown = shownLines(), at = editor.lineTable.line(of: head)
        if center, !shown.contains(at) { editor.centerOn(head) } else { view.scrollRangeToVisible(NSRange(location: head, length: 0)) }
        view.needsDisplay = true
    }

    /// Someone else moved the caret or selected: the mouse, a command of the menu, Moka going to a place.
    func selectionChanged(chosen: Bool) {
        guard !isMoving, mode != .insert, !editor.hasExtraCarets else { return }
        let s = editor.selectedRange
        wantedColumn = nil
        if s.length > 0, chosen {
            anchor = s.location; head = t.before(NSMaxRange(s))
            mode = .visual
        } else { head = s.location; mode = .normal }
        view.needsDisplay = true
    }

    private func leaveVisual() {
        guard isVisual else { return }
        lastVisual = (anchor, head, mode)
        mode = .normal
        moveTo(head)
    }

    private func shownLines() -> ClosedRange<Int> {
        guard let lm = view.layoutManager, let tc = view.textContainer, t.length > 0 else { return 0...0 }
        let height = max(1, lm.defaultLineHeight(for: editor.font)), clip = editor.scrollView.contentView.bounds
        let glyphs = lm.glyphRange(forBoundingRect: clip.insetBy(dx: 0, dy: min(height / 2, clip.height / 3)), in: tc)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let a = editor.lineTable.line(of: chars.location)
        return a...max(a, editor.lineTable.line(of: max(chars.location, NSMaxRange(chars) - 1)))
    }

    private enum Edge { case top, bottom }
    private func scroll(toShow edge: Edge) {
        guard let r = view.lineRect(editor.lineTable.line(of: head)) else { return }
        let clip = editor.scrollView.contentView
        scroll(to: edge == .top ? r.minY : r.maxY - clip.bounds.height)
    }
    private func scroll(lines: Int) {
        let height = view.layoutManager?.defaultLineHeight(for: editor.font) ?? 15
        scroll(to: editor.scrollView.contentView.bounds.minY + CGFloat(lines) * height)
        let shown = shownLines(), at = editor.lineTable.line(of: head)
        if !pending.isEmpty, ["<C-e>", "<C-y>"].contains(pending.last), !shown.contains(at) {
            moveTo(editor.lineTable.lineStart(at < shown.lowerBound ? shown.lowerBound : shown.upperBound))
        }
    }
    private func scroll(to y: CGFloat) {
        let clip = editor.scrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(0, y), max(0, view.frame.height - clip.bounds.height))))
        editor.scrollView.reflectScrolledClipView(clip)
    }

    // MARK: Editing

    private func changed(_ change: Change) { lastChange = change }

    private func apply(_ op: Operator, _ range: NSRange, linewise: Bool, _ register: Character?, _ change: Change, times: Int = 1) throws {
        let at = range.location, text = t.s.substring(with: range)
        if case .yank = op { return yank(range, linewise, register, moving: true) }
        guard view.isEditable else { throw Stop.wrong }
        switch op {
        case .yank: break
        case .delete:
            guard range.length > 0 else { return }
            write(range, linewise, register)
            var r = range
            // The last line goes with the break before it.
            if linewise, NSMaxRange(r) == t.length, at > 0, !text.hasSuffix("\n") { let cut = t.lineEnd(at - 1); r = NSRange(location: cut, length: NSMaxRange(r) - cut) }
            place(r.location)
            editor.replace(r, with: "")
            changed(change)
            moveTo(linewise ? t.firstNonBlank(min(at, t.length) == t.length && t.length > 0 && t.char(t.length - 1) == 10 && r.location == at ? t.length - 1 : min(at, t.length)) : at)
        case .change:
            let before = editor.text.hashValue
            write(range, linewise, register)
            let from = linewise ? t.firstNonBlank(at) : at
            let to = linewise ? max(from, text.hasSuffix("\n") ? t.lineEnd(max(at, NSMaxRange(range) - 1)) : NSMaxRange(range)) : NSMaxRange(range)
            place(from)
            if to > from { editor.replace(NSRange(location: from, length: to - from), with: "") }
            insert(at: from, 1, change, before: before)
        case .shift(let out):
            var r = range
            for _ in 0..<times {
                editor.shiftLines(NSRange(location: r.location, length: max(0, r.length)), outdent: out)
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count - (text.hasSuffix("\n") ? 2 : 1)
                r.length = t.lineEnd(line(from: at, max(0, lines))) - at
            }
            changed(change); moveTo(t.firstNonBlank(at))
        case .letters(let f):
            place(at)
            editor.replace(range, with: f(text))
            changed(change); moveTo(at)
        case .comment:
            isMoving = true
            view.setSelectedRange(range)
            editor.toggleComment()
            isMoving = false
            changed(change); moveTo(t.firstNonBlank(at))
        }
    }

    private func visual(_ op: Operator, _ register: Character?, _ times: Int, _ change: Change) {
        let linewise = mode == .visualLine, range = selection()
        leaveVisual()
        var change = change
        change.span = (editor.lineTable.line(of: max(range.location, NSMaxRange(range) - 1)) - editor.lineTable.line(of: range.location), range.length, linewise)
        change.count = nil
        if case .shift = op { try? apply(op, NSRange(location: t.lineStart(range.location), length: NSMaxRange(range) - t.lineStart(range.location)), linewise: true, register, change, times: times) }
        else { try? apply(op, range, linewise: linewise, register, change) }
    }

    private func join(_ n: Int, _ change: Change, spaced: Bool = true) {
        var at = head
        for _ in 0..<n {
            let end = t.lineEnd(at), next = t.nextLine(at)
            guard next > end, view.isEditable else { break }
            let from = spaced ? t.firstNonBlank(next) : next
            let space = spaced && from < t.length && !t.isBreak(from) && t.char(from) != 41 && end > t.lineStart(end) && !t.isBlank(t.char(end - 1))
            editor.replace(NSRange(location: end, length: from - end), with: space ? " " : "")
            at = end
        }
        changed(change); moveTo(at)
    }

    private func add(_ n: Int, _ change: Change) throws {
        let line = NSRange(location: t.lineStart(head), length: t.lineEnd(head) - t.lineStart(head))
        let re = try NSRegularExpression(pattern: #"(?<![\w])-?\d+|\d+"#)
        guard let m = re.matches(in: editor.text, range: line).first(where: { NSMaxRange($0.range) > head })?.range,
              let value = Int(t.s.substring(with: m)) else { throw Stop.wrong }
        let text = String(value &+ n)
        editor.replace(m, with: text)
        changed(change); moveTo(m.location + (text as NSString).length - 1)
    }

    // MARK: Registers

    private func read(_ name: Character?) -> Register? {
        if name == "+" || name == "*" { return NSPasteboard.general.string(forType: .string).map { Register(text: $0, linewise: $0.hasSuffix("\n")) } }
        return Self.registers[name.map { Character($0.lowercased()) } ?? "\""]
    }

    private func write(_ range: NSRange, _ linewise: Bool, _ name: Character?, yanked: Bool = false) {
        var r = Register(text: t.s.substring(with: range), linewise: linewise)
        if linewise, !r.text.hasSuffix("\n") { r.text += "\n" }
        switch name {
        case "_": return
        case "+", "*":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(r.text, forType: .string)
        case let c? where c.isUppercase:
            let old = Self.registers[Character(c.lowercased())]
            Self.registers[Character(c.lowercased())] = Register(text: (old?.text ?? "") + r.text, linewise: linewise || old?.linewise == true)
        case let c?: Self.registers[c] = r
        case nil: if yanked { Self.registers["0"] = r }
        }
        Self.registers["\""] = r
    }

    private func yank(_ range: NSRange, _ linewise: Bool, _ register: Character?, moving: Bool = false) {
        write(range, linewise, register, yanked: true)
        moveTo(moving ? (linewise ? max(range.location, min(head, range.location)) : range.location) : head)
    }

    private func put(_ name: Character?, _ n: Int, after: Bool, _ change: Change) throws {
        guard view.isEditable, let r = read(name), !r.text.isEmpty else { throw Stop.wrong }
        var text = String(repeating: r.text, count: n)
        if r.linewise {
            let end = t.lineEnd(head), next = t.nextLine(head)
            var at = after ? next : t.lineStart(head), first = at
            if after, next == end { text = "\n" + text.dropLast(); at = end; first = end + 1 }   // the last line has no break to go after
            editor.replace(NSRange(location: at, length: 0), with: text)
            changed(change)
            return moveTo(t.firstNonBlank(first))
        }
        let at = after && head < t.lineEnd(head) ? t.after(head) : head
        editor.replace(NSRange(location: at, length: 0), with: text)
        changed(change)
        moveTo(text.contains("\n") ? at : t.before(at + (text as NSString).length))
    }

    // MARK: Insert mode

    private func insert(at i: Int, _ times: Int, _ change: Change, before: Int? = nil) {
        guard view.isEditable else { NSSound.beep(); return }
        place(i)
        inserting = (NSRange(location: i, length: 0), times, before ?? editor.text.hashValue)
        changed(change)
        mode = .insert
    }

    private func leaveInsert() {
        editor.completion.dismiss(); editor.signature.dismiss()
        guard let i = inserting else { mode = .normal; moveTo(editor.selectedRange.location - 1); return }
        let typed = t.s.substring(with: NSIntersectionRange(i.range, NSRange(location: 0, length: t.length)))
        var at = editor.selectedRange.location
        if i.times > 1, !typed.isEmpty {
            let more = String(repeating: typed, count: min(i.times, 1000) - 1)
            editor.replace(NSRange(location: at, length: 0), with: more)
            at += (more as NSString).length
        }
        inserting = nil
        lastChange?.typed = typed
        marks["^"] = at
        let after = editor.text.hashValue
        if after != i.before { undoTo[after] = i.before; redoTo[i.before] = after }
        mode = .normal
        moveTo(at > t.lineStart(at) ? t.before(at) : at)
    }

    /// The text changed: what is being typed grows, and the marks go with their characters.
    func edited(_ new: NSRange, _ delta: Int) {
        let old = NSRange(location: new.location, length: new.length - delta)
        for (name, at) in marks where at >= NSMaxRange(old) { marks[name] = at + delta }
        if let v = lastVisual, min(v.anchor, v.head) >= NSMaxRange(old) { lastVisual = (v.anchor + delta, v.head + delta, v.mode) }
        guard var r = inserting?.range else { return }
        if old.location >= r.location, NSMaxRange(old) <= NSMaxRange(r) { r.length += delta }
        else if NSMaxRange(old) <= r.location { r.location += delta }
        else if old.location >= NSMaxRange(r) { r = new }   // the caret had been taken elsewhere
        else { r = NSRange(location: min(r.location, new.location), length: max(0, NSMaxRange(r) + delta - min(r.location, new.location))) }
        inserting?.range = r
    }

    private func again(_ count: Int?) throws {
        guard let last = lastChange else { throw Stop.wrong }
        let n = count ?? last.count
        var keys = last.keys
        if let span = last.span {
            anchor = head
            mode = span.linewise ? .visualLine : .visual
            head = span.linewise ? line(from: head, span.lines) : min(t.length, head + max(0, span.chars - 1))
        } else if let n { keys = String(n).map(String.init) + keys }
        feeding += 1
        defer { feeding -= 1 }
        try command(keys)
        if mode == .insert {
            if let typed = last.typed, !typed.isEmpty {
                let at = editor.selectedRange.location
                editor.replace(NSRange(location: at, length: 0), with: typed, selection: NSRange(location: at + (typed as NSString).length, length: 0))
            }
            leaveInsert()
        }
        lastChange = Change(keys: last.keys, count: n, typed: last.typed, span: last.span)
    }

    private func history(undo: Bool, _ n: Int) {
        guard let manager = view.undoManager else { return }
        isMoving = true
        for _ in 0..<n {
            func can() -> Bool { undo ? manager.canUndo : manager.canRedo }
            guard can() else { message = undo ? "Nothing to undo" : "Nothing to redo"; break }
            let goal = (undo ? undoTo : redoTo)[editor.text.hashValue]
            var left = goal == nil ? 1 : 200
            repeat { undo ? manager.undo() : manager.redo(); left -= 1 } while left > 0 && can() && editor.text.hashValue != goal
        }
        isMoving = false
        moveTo(editor.selectedRange.location)
    }

    // MARK: The command line

    private func colon(_ line: String) {
        var rest = line.trimmingCharacters(in: .whitespaces)[...]
        let table = editor.lineTable, here = table.line(of: head), last = table.lineCount - 1
        func address() -> Int? {
            var at: Int?
            if let c = rest.first {
                if c == "." { at = here; rest.removeFirst() } else if c == "$" { at = last; rest.removeFirst() }
                else if c == "'", let m = rest.dropFirst().first { rest.removeFirst(2); at = mark(m).map { table.line(of: min($0, t.length)) } }
                else if c.isNumber { let d = rest.prefix { $0.isNumber }; rest = rest.dropFirst(d.count); at = (Int(d) ?? 1) - 1 }
            }
            while let c = rest.first, c == "+" || c == "-" {
                rest.removeFirst()
                let d = rest.prefix { $0.isNumber }
                rest = rest.dropFirst(d.count)
                at = (at ?? here) + (c == "+" ? 1 : -1) * (Int(d) ?? 1)
            }
            return at.map { min(max(0, $0), last) }
        }
        leaveVisual()
        var range: ClosedRange<Int>?
        if rest.first == "%" { rest.removeFirst(); range = 0...last }
        else if let a = address() {
            var b = a
            if rest.first == "," { rest.removeFirst(); b = address() ?? here }
            range = min(a, b)...max(a, b)
        }
        let command = rest.trimmingCharacters(in: .whitespaces), lines = range ?? here...here
        let chars = NSRange(location: table.lineStart(lines.lowerBound), length: t.nextLine(table.lineStart(lines.upperBound)) - table.lineStart(lines.lowerBound))
        if command.isEmpty { if let range { jumped(); moveTo(t.firstNonBlank(table.lineStart(range.upperBound)), center: true) }; return }
        if command.first == "s", let sign = command.dropFirst().first, !sign.isLetter, !sign.isNumber, !sign.isWhitespace { return substitute(command.dropFirst(), sign, lines) }
        let change = Change(keys: [":", line], count: nil)
        switch command {
        case "w", "w!", "up", "update": send("saveDocument:")
        case "wa", "wall": send("saveAllDocuments:")
        case "q", "q!", "quit", "clo", "close", "bd", "bdelete": send("closeTab:")
        case "wq", "x", "wq!", "x!": send("saveDocument:"); send("closeTab:")
        case "bn", "bnext", "tabn", "tabnext": send("nextTab:")
        case "bp", "bprevious", "tabp", "tabprevious": send("previousTab:")
        case "vs", "vsp", "vsplit": send("openInOtherSplit:")
        case "sp", "split": send("openInSplitDown:")
        case "on", "only": send("unsplit:")
        case "e", "edit", "find", "fin": send("quickOpenFile:")
        case "noh", "nohl", "nohlsearch": break
        case "d", "delete": try? apply(.delete, chars, linewise: true, nil, change)
        case "y", "yank": yank(chars, true, nil)
        case ">", "<": try? apply(.shift(command == "<"), chars, linewise: true, nil, change)
        default: message = "Not a command here: \(command)"
        }
    }

    private func substitute(_ command: Substring, _ sign: Character, _ lines: ClosedRange<Int>) {
        var parts = [""], it = command.dropFirst()
        while let c = it.popFirst() {
            if c == "\\", let n = it.popFirst() { parts[parts.count - 1] += n == sign ? String(n) : "\\\(n)" }
            else if c == sign, parts.count < 3 { parts.append("") } else { parts[parts.count - 1].append(c) }
        }
        let flags = parts.count > 2 ? parts[2].trimmingCharacters(in: .whitespaces) : "", with = parts.count > 1 ? parts[1] : ""
        guard flags.allSatisfy({ "giI".contains($0) }) else { message = "Only the flags g and i work here"; return }
        guard let re = parts[0].isEmpty ? Self.search?.regex : VimText.regex(parts[0], ignoreCase: flags.contains("i")) else { message = "Not a pattern: \(parts[0])"; return }
        let table = editor.lineTable, from = table.lineStart(lines.lowerBound), to = t.lineEnd(table.lineStart(lines.upperBound)), s = editor.text
        var out = "", copied = from, count = 0, lastLine = -1, line = lines.lowerBound
        for m in re.matches(in: s, range: NSRange(location: from, length: to - from)) {
            line = table.line(of: m.range.location)
            if line == lastLine, !flags.contains("g") { continue }
            lastLine = line
            out += t.s.substring(with: NSRange(location: copied, length: m.range.location - copied)) + VimText.replacement(with, for: m, in: t.s)
            copied = NSMaxRange(m.range)
            count += 1
        }
        if !parts[0].isEmpty { Self.search = (re, true) }
        guard count > 0 else { message = "Not found: \(parts[0])"; return }
        guard view.isEditable else { return }
        out += t.s.substring(with: NSRange(location: copied, length: to - copied))
        let tail = t.length - to
        place(from)
        editor.replace(NSRange(location: from, length: to - from), with: out)
        message = "\(count) replaced"
        // On the last line it changed.
        let added = editor.lineTable.line(of: t.length - tail) - lines.upperBound
        moveTo(editor.lineTable.lineStart(lastLine + max(0, added)))
    }

    /// The first match while a search is being typed.
    func preview(_ text: String, forward: Bool) {
        guard !text.isEmpty, let re = VimText.regex(text, ignoreCase: text == text.lowercased()), let m = match(re, from: head, forward) else {
            view.scrollRangeToVisible(NSRange(location: head, length: 0)); return
        }
        view.scrollRangeToVisible(m)
        view.showFindIndicator(for: m)
    }

    // MARK: Showing it

    private func modeChanged() {
        view.insertionPointColor = mode == .insert ? editor.theme.foreground : .clear
        view.needsDisplay = true
        show()
    }
    private func show() {
        editor.showVimMessage(message)
        editor.delegate?.editorVimStatusChanged(editor)
    }

    /// The block over the character the caret is on.
    func drawCaret(in dirty: NSRect) {
        guard mode != .insert, !editor.hasExtraCarets, editor.isFocused, var r = editor.caretRect(at: min(head, t.length)) else { return }
        let next = head < t.length && !t.isBreak(head) ? editor.caretRect(at: t.after(head)) : nil
        r.size.width = next.map { $0.minY == r.minY && $0.minX > r.minX ? $0.minX - r.minX : 0 }.flatMap { $0 > 1 ? $0 : nil }
            ?? ("m" as NSString).size(withAttributes: [.font: editor.font]).width
        guard r.intersects(dirty) else { return }
        editor.theme.foreground.withAlphaComponent(0.45).setFill()
        r.fill(using: .sourceOver)
    }
}
