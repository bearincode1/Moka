import AppKit
import MokaCore
import MokaIndex

/// A PHP file or a folder of them with another name: its classes follow it, and so does every place that names them.
enum PHPFileRename {
    /// Files that are not PHP and may name a class in full.
    static let textExtensions: Set<String> = ["twig", "yaml", "yml", "xml", "neon", "json"]

    static func isPHP(_ path: String) -> Bool { path.hasSuffix(".php") && !path.hasSuffix(".blade.php") }

    static func isName(_ s: String) -> Bool { s.range(of: #"^[A-Za-z_\x{80}-\x{10FFFF}][A-Za-z0-9_\x{80}-\x{10FFFF}]*$"#, options: .regularExpression) != nil }

    /// The caret is on the name of the class the file is called after.
    static func isClassOfItsFile(_ name: String, at line: Int, in text: String, path: String) -> Bool {
        guard isPHP(path), baseName(path) == name else { return false }
        return PHPSymbolExtractor.extract(source: text, path: path).symbols.contains { $0.kind.isType && $0.name == name && $0.line == line }
    }

    private static func read(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).flatMap { String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .isoLatin1) }
    }

    private static func baseName(_ path: String) -> String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }

    /// The changes that go with moving `old` to `new`, in the files as they are before it. None when no class changes its name.
    /// `open` is what the editor has for the files that are open.
    static func changes(from old: String, to new: String, root: String, excluded: [String], open: [String: String]) -> [ProjectReplace.Change] {
        var namespaces: [String: String?] = [:]
        func namespace(of path: String) -> String? {
            let dir = (path as NSString).deletingLastPathComponent
            if let known = namespaces[dir] { return known }
            let ns = FileTemplates.psr4Namespace(for: path, root: root).flatMap { $0.split(separator: "\\").allSatisfy { isName(String($0)) } ? $0 : nil }
            namespaces[dir] = .some(ns)
            return ns
        }

        // The files that move, and their classes before and after.
        var isFolder: ObjCBool = false
        FileManager.default.fileExists(atPath: old, isDirectory: &isFolder)
        var moving: [(old: String, new: String)] = []
        if isFolder.boolValue {
            FileWalk.files(in: old, excluded: Set(excluded + ["vendor", "node_modules"])) { rel in
                if isPHP(rel) { moving.append((old + "/" + rel, new + "/" + rel)) }
                return true
            }
        } else if isPHP(old), isPHP(new) { moving = [(old, new)] }
        var classes: [String: String] = [:], spaces: [String: (old: String, new: String)] = [:]
        for file in moving {
            guard let source = open[file.old] ?? read(file.old) else { continue }
            let symbols = PHPSymbolExtractor.extract(source: source, path: file.old)
            let was = symbols.namespace ?? ""
            var now = was
            if !was.isEmpty, namespace(of: file.old) == was, let ns = namespace(of: file.new) { now = ns }
            if now != was { spaces[file.old] = (was, now) }
            let name = baseName(file.old), newName = baseName(file.new)
            for s in symbols.symbols where s.kind.isType {
                let space = String(s.qualifiedName.dropLast(s.name.count))   // with its "\"
                let short = s.name == name && isName(newName) ? newName : s.name
                let full = (space == was + "\\" && now != was ? now + "\\" : space) + short
                if full != s.qualifiedName { classes[s.qualifiedName] = full }
            }
        }
        guard !classes.isEmpty || !spaces.isEmpty else { return [] }

        // The files that say one of those names.
        var paths = Set(moving.map(\.old))
        FileWalk.files(in: root, excluded: Set(excluded + ["vendor", "node_modules"])) { rel in
            if rel.hasSuffix(".php") || textExtensions.contains((rel as NSString).pathExtension.lowercased()) { paths.insert(root + "/" + rel) }
            return !Task.isCancelled
        }
        let words = Set(classes.keys.map { Array(($0.split(separator: "\\").last ?? "").utf8) })
        let files = paths.sorted { a, b in (spaces[a] != nil || moving.first?.old == a ? 0 : 1, a) < (spaces[b] != nil || moving.first?.old == b ? 0 : 1, b) }
        var found = [[ProjectReplace.Change]](repeating: [], count: files.count)
        let declared = spaces.isEmpty ? Declared(files: []) : Declared(files: files.filter(isPHP))
        let lock = NSLock(), map = classes, moved = spaces
        DispatchQueue.concurrentPerform(iterations: files.count) { i in
            let path = files[i]
            if open[path] == nil, moved[path] == nil, let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int, size > 2_000_000 { return }
            let source = open[path] ?? read(path)
            guard let source, moved[path] != nil || says(source, words) else { return }
            let edits: [PHPRename.Edit]
            if isPHP(path) {
                let space = moved[path]
                edits = PHPRename.edits(in: source, classes: map, namespace: space) { declared.contains($0) }
            } else { edits = PHPRename.edits(inText: source, classes: map) }
            let list = changes(edits, in: source, path: path)
            lock.lock(); found[i] = list; lock.unlock()
        }
        return found.flatMap { $0 }
    }

    /// The project's classes by full name, looked for in the files called after them: a namespace may be in several folders.
    private final class Declared: @unchecked Sendable {
        private let files: [String: [String]]
        private var known: [String: Bool] = [:]
        private let lock = NSLock()
        init(files: [String]) { self.files = Dictionary(grouping: files) { baseName($0).lowercased() } }

        func contains(_ name: String) -> Bool {
            let full = name.lowercased()
            lock.lock(); defer { lock.unlock() }
            if let answer = known[full] { return answer }
            let short = full.split(separator: "\\").last.map(String.init) ?? full
            let found = (files[short] ?? []).contains { path in
                guard let source = read(path) else { return false }
                return PHPSymbolExtractor.extract(source: source, path: path).symbols.contains { $0.kind.isType && $0.qualifiedName.lowercased() == full }
            }
            known[full] = found
            return found
        }
    }

    /// Whether one of `words` is in the text as a whole word.
    private static func says(_ source: String, _ words: Set<[UInt8]>) -> Bool {
        var source = source
        return source.withUTF8 { b in
            func isWord(_ c: UInt8) -> Bool { c >= 128 || c == 95 || (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) }
            var i = 0
            while i < b.count {
                guard isWord(b[i]) else { i += 1; continue }
                var j = i + 1
                while j < b.count, isWord(b[j]) { j += 1 }
                if words.contains(Array(b[i..<j])) { return true }
                i = j
            }
            return false
        }
    }

    /// Edits as lines of the list. None goes over the end of a line but for the text it puts.
    static func changes(_ edits: [PHPRename.Edit], in source: String, path: String) -> [ProjectReplace.Change] {
        let bytes = Array(source.utf8)
        var out: [ProjectReplace.Change] = [], line = 0, start = 0, at = 0
        for e in edits {
            while at < e.range.lowerBound {
                if bytes[at] == 10 { line += 1; start = at + 1 }
                at += 1
            }
            var end = bytes[start...].firstIndex(of: 10) ?? bytes.count
            while end > start, bytes[end - 1] == 13 { end -= 1 }
            guard e.range.upperBound <= end else { continue }
            func length(_ r: Range<Int>) -> Int { String(decoding: bytes[r], as: UTF8.self).utf16.count }
            out.append(.init(match: ResultLine(path: path, line: line, column: length(start..<e.range.lowerBound), length: length(e.range),
                                               text: String(decoding: bytes[start..<end], as: UTF8.self)), newText: e.text))
        }
        return out
    }
}

private extension SymbolInfo.Kind {
    var isType: Bool { self == .class || self == .interface || self == .trait || self == .enum }
}

extension ProjectWindowController {
    /// Gives a file or a folder another name or place. When classes change theirs with it, the changes are listed first,
    /// and nothing is done until the user says so there.
    func rename(_ old: String, to new: String) {
        guard old != new, let ctx = current else { return }
        guard mayMove(old, to: new) else { return }
        let docs = contexts.values.flatMap(\.documents)
        let open = Dictionary(docs.map { ($0.path, $0.text) }) { a, _ in a }
        let root = ctx.path, excluded = settings.excludedFolders + projectSettings.excludedFolders
        statusBar.progress.stringValue = "Looking for what names it…"
        renameTask?.cancel()
        renameTask = Task { [weak self] in
            let changes = await Task.detached(priority: .userInitiated) {
                PHPFileRename.changes(from: old, to: new, root: root, excluded: excluded, open: open)
            }.value
            guard let self, !Task.isCancelled else { return }
            statusBar.progress.stringValue = ""
            guard !changes.isEmpty else { move(old, to: new); return }
            propose(changes, from: old, to: new, root: root)
        }
    }

    private func propose(_ changes: [ProjectReplace.Change], from old: String, to new: String, root: String) {
        let name = (old as NSString).lastPathComponent
        let folder = (old as NSString).deletingLastPathComponent
        let newName = new.hasPrefix(folder + "/") ? String(new.dropFirst(folder.count + 1)) : new.hasPrefix(root + "/") ? String(new.dropFirst(root.count + 1)) : new
        let count = ResultsPanel.count(changes.count, "change") + " in " + ResultsPanel.count(Set(changes.map(\.match.path)).count, "file")
        projectSearchTask?.cancel()
        setBottomTool(.find)
        var made: [String] = []
        findPanel.propose(.init(verb: "Rename", doing: "Renaming…", done: "Renamed \(name) to \(newName)", apply: { [weak self] changes in
            guard let self else { return }
            guard mayMove(old, to: new) else { return findPanel.gaveUp("Not renamed: \(name) or \(newName) changed place meanwhile.") }
            if let doc = documents(movingWith: old).first(where: { $0.diskConflict != nil }) {
                return findPanel.gaveUp("Not renamed: \(doc.name) changed on disk too. Choose which version stays first.")
            }
            write(changes) { [weak self] replaced, leftAlone, records in
                guard let self else { return }
                guard let folders = move(old, to: new) else { return undoReplace(records) }   // it has said why
                made = folders
                findPanel.replaced(replaced, leftAlone: leftAlone, records: records)
            }
        }, undo: { [weak self] records in
            guard let self else { return }
            guard mayMove(new, to: old), move(new, to: old) != nil else { return findPanel.gaveUp("Not undone: \(newName) is no longer there, or there is another \(name).") }
            for f in made.reversed() where (try? FileManager.default.contentsOfDirectory(atPath: f))?.isEmpty == true { try? FileManager.default.removeItem(atPath: f) }
            fileTree.refresh(changedPaths: made)
            undoReplace(records)
        }), title: "Rename \(name) to \(newName): \(count)", root: root, changes: changes)
    }

    private func documents(movingWith path: String) -> [Document] {
        contexts.values.flatMap(\.documents).filter { $0.path == path || $0.path.hasPrefix(path + "/") }
    }

    /// Says why not when there is something at `new`, or nothing at `old`.
    private func mayMove(_ old: String, to new: String) -> Bool {
        let files = FileManager.default
        // On a disk that takes `cart.php` and `Cart.php` for the same, the new name is there already.
        let isSame = old.lowercased() == new.lowercased()
        let why = !files.fileExists(atPath: old) ? "“\((old as NSString).lastPathComponent)” is no longer there."
            : files.fileExists(atPath: new) && !isSame ? "There is already a “\((new as NSString).lastPathComponent)” there." : nil
        guard let why else { return true }
        NSSound.beep()
        statusBar.progress.stringValue = "Not renamed. " + why
        return false
    }

    /// Moves it, and what is open of it stays open. Returns the folders made for it, or nil when it could not be moved.
    @discardableResult
    private func move(_ old: String, to new: String) -> [String]? {
        var made: [String] = [], folder = (new as NSString).deletingLastPathComponent
        while !FileManager.default.fileExists(atPath: folder), folder.count > 1 { made.insert(folder, at: 0); folder = (folder as NSString).deletingLastPathComponent }
        do {
            try FileManager.default.createDirectory(atPath: (new as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: old, toPath: new)
        } catch {
            NSAlert(error: error).runInStyle()
            return nil
        }
        func moved(_ path: String) -> String? { path == old ? new : path.hasPrefix(old + "/") ? new + path.dropFirst(old.count) : nil }
        if breakpoints.keys.contains(where: { moved($0) != nil }) {
            breakpoints = Dictionary(breakpoints.map { (moved($0.key) ?? $0.key, $0.value) }) { a, _ in a }
        }
        for ctx in contexts.values {
            for doc in ctx.documents {
                guard let path = moved(doc.path) else { continue }
                let was = doc.path
                documentClosed(doc, in: ctx)
                ctx.panes.rename(was, to: path)
                if sideFiles.remove(was) != nil { sideFiles.insert(path) }
                if Language.detect(path: path) == Language.detect(path: was) || doc.isDirty {
                    doc.moved(to: path)
                    documentOpened(doc, in: ctx)
                } else {   // coloured and checked as what it is now
                    let active = ctx.activeIndex
                    ctx.documents.removeAll { $0 === doc }
                    openDocument(path, in: ctx, activate: false)
                    ctx.activeIndex = min(active, ctx.documents.count - 1)
                }
            }
            ctx.recentFiles = ctx.recentFiles.map { moved($0) ?? $0 }
            ctx.closedTabs = ctx.closedTabs.map { moved($0) ?? $0 }
            ctx.backStack = ctx.backStack.map { (moved($0.0) ?? $0.0, $0.1) }
            ctx.forwardStack = ctx.forwardStack.map { (moved($0.0) ?? $0.0, $0.1) }
            for (path, offset) in ctx.cursorOffsets { if let to = moved(path) { ctx.cursorOffsets[path] = nil; ctx.cursorOffsets[to] = offset } }
        }
        current.activatePaneTab()
        refreshEditorArea()
        fileTree.refresh(changedPaths: [old, new] + made)
        agentFileSaved(new)
        scheduleStateSave()
        return made
    }
}
