import AppKit
import MokaCore

/// Replace in Project: what each match of a search becomes, and writing it.
enum ProjectReplace {
    /// A search and what takes the place of its matches.
    struct Rule {
        let replacement: String
        /// Nil for a plain text, and for an expression that is not valid here.
        private let expression: NSRegularExpression?
        private let isRegex: Bool

        init(query: String, replacement: String, caseSensitive: Bool, regex: Bool) {
            self.replacement = replacement
            isRegex = regex
            expression = regex ? try? NSRegularExpression(pattern: query, options: caseSensitive ? [] : [.caseInsensitive]) : nil
        }

        /// The text `match` becomes, or nil when the expression does not find that same match: the search is ripgrep's,
        /// whose expressions are not quite these, and a guess must not be written.
        func newText(for match: ResultLine) -> String? {
            guard isRegex else { return replacement }
            let line = match.text as NSString
            guard let expression, match.column <= line.length,
                  let m = expression.firstMatch(in: match.text, options: [.anchored, .withTransparentBounds, .withoutAnchoringBounds],
                                                range: NSRange(location: match.column, length: line.length - match.column)),
                  m.range.length == match.length else { return nil }
            return expand(m, in: line)
        }

        /// `$1` and `${1}` are groups, `$0` the match, `\n` and `\t` what they say, and `\` before anything else that thing.
        private func expand(_ m: NSTextCheckingResult, in line: NSString) -> String {
            var out = ""
            var rest = Substring(replacement)
            while let c = rest.popFirst() {
                if c == "\\", let next = rest.popFirst() {
                    out.append(next == "n" ? "\n" : next == "t" ? "\t" : next)
                } else if c == "$" {
                    let braced = rest.first == "{"
                    let digits = rest.dropFirst(braced ? 1 : 0).prefix { $0.isASCII && $0.isNumber }
                    // As many digits as make a group there is: "$12" with one group is the first and a 2.
                    var used = digits
                    while let n = Int(used), n >= m.numberOfRanges, !braced { used = used.dropLast() }
                    let after = rest[used.endIndex...]
                    if let n = Int(used), n < m.numberOfRanges, !braced || after.first == "}" {
                        if m.range(at: n).location != NSNotFound { out += line.substring(with: m.range(at: n)) }
                        rest = braced ? after.dropFirst() : after
                    } else {
                        out.append(c)
                    }
                } else {
                    out.append(c)
                }
            }
            return out
        }
    }

    struct Change {
        var match: ResultLine
        var newText: String
    }

    /// A file as it was and as it was left, to go back.
    struct Record: Equatable {
        var path: String
        var before: Data
        var after: Data
    }

    struct Outcome {
        var replaced = 0
        /// Matches left alone: their line is not the one listed any more, or the file is in another encoding.
        var skipped: [ResultLine] = []
        var record: Record?
    }

    /// `before` with the changes that still fit it. Bytes, not text: line ends, a byte order mark and whatever the rest of
    /// the file is written in stay as they are.
    static func apply(_ changes: [Change], to before: Data, path: String) -> Outcome {
        var outcome = Outcome()
        let byLine = Dictionary(grouping: changes) { $0.match.line }
        let bytes = [UInt8](before)
        let isUTF8 = String(data: before, encoding: .utf8) != nil
        var after = Data(capacity: bytes.count)
        var copied = 0, start = 0, number = 0
        let lastLine = byLine.keys.max() ?? -1
        while start <= bytes.count, number <= lastLine {
            let end = bytes[start...].firstIndex(of: 10) ?? bytes.count
            var from = start, to = end
            while to > from, bytes[to - 1] == 13 { to -= 1 }
            var compared: String?, isListed = false   // once for all the matches of a line: minified, it is the whole file
            for change in (byLine[number] ?? []).sorted(by: { $0.match.column < $1.match.column }) {
                let text = change.match.text
                if text != compared {
                    let mark: [UInt8] = [0xEF, 0xBB, 0xBF]
                    from = number == 0 && bytes.starts(with: mark) && !text.utf8.starts(with: mark) ? start + mark.count : start
                    isListed = from <= to && bytes[from..<to].elementsEqual(text.utf8)
                    compared = text
                }
                let units = text.utf16
                guard isListed, change.match.column + change.match.length <= units.count,
                      isUTF8 || change.newText.utf8.allSatisfy({ $0 < 0x80 }) else { outcome.skipped.append(change.match); continue }
                let first = units.index(units.startIndex, offsetBy: change.match.column)
                let last = units.index(first, offsetBy: change.match.length)
                let at = from + text.utf8.distance(from: text.startIndex, to: first)
                let upTo = at + text.utf8.distance(from: first, to: last)
                guard at >= copied else { outcome.skipped.append(change.match); continue }
                after.append(contentsOf: bytes[copied..<at])
                let windowsLine = end < bytes.count && to < end
                after.append(contentsOf: (windowsLine ? change.newText.replacingOccurrences(of: "\n", with: "\r\n") : change.newText).utf8)
                copied = upTo
                outcome.replaced += 1
            }
            start = end + 1
            number += 1
        }
        for (line, rest) in byLine where line >= number { outcome.skipped += rest.map(\.match) }   // the file is shorter now
        guard outcome.replaced > 0 else { return outcome }
        after.append(contentsOf: bytes[copied...])
        outcome.record = Record(path: path, before: before, after: after)
        return outcome
    }

    /// Writes the changes of one file that is not open.
    static func write(_ changes: [Change], to path: String) -> Outcome {
        guard let before = FileManager.default.contents(atPath: path) else { return Outcome(skipped: changes.map(\.match)) }
        let outcome = apply(changes, to: before, path: path)
        guard let record = outcome.record else { return outcome }
        return put(record.after, at: path) ? outcome : Outcome(skipped: changes.map(\.match))
    }

    /// Takes a file back to how it was, unless something else has changed it since.
    static func undo(_ record: Record) -> Bool {
        FileManager.default.contents(atPath: record.path) == record.after && put(record.before, at: record.path)
    }

    private static func put(_ data: Data, at path: String) -> Bool {
        (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
    }
}

extension ProjectWindowController {
    private func openDocument(at path: String) -> Document? { contexts.values.lazy.compactMap { $0.document(for: path) }.first }

    /// Writes what the Find panel sends: files that are open through their editor, the others on disk.
    func replace(_ changes: [ProjectReplace.Change]) {
        write(changes) { [weak self] in self?.findPanel.replaced($0, leftAlone: $1, records: $2) }
    }

    /// `then` gets how many were made, those left alone, and the files as they were.
    func write(_ changes: [ProjectReplace.Change], then: @escaping (Int, [ResultLine], [ProjectReplace.Record]) -> Void) {
        let files = Dictionary(grouping: changes) { $0.match.path }.sorted { $0.key < $1.key }
        var outcomes: [ProjectReplace.Outcome] = []
        var closed: [(path: String, changes: [ProjectReplace.Change])] = []
        for (path, list) in files {
            if let doc = openDocument(at: path) { outcomes.append(replace(list, in: doc)) } else { closed.append((path, list)) }
        }
        let onDisk = closed
        Task {
            outcomes += await Task.detached(priority: .userInitiated) { onDisk.map { ProjectReplace.write($0.changes, to: $0.path) } }.value
            let records = outcomes.compactMap(\.record)
            for r in records {
                guard let before = Document.decode(r.before), let after = Document.decode(r.after) else { continue }
                LocalHistory.record(path: r.path, text: before)
                LocalHistory.record(path: r.path, text: after)
            }
            if let first = records.first { agentFileSaved(first.path) }
            then(outcomes.reduce(0) { $0 + $1.replaced }, outcomes.flatMap(\.skipped), records)
        }
    }

    private func replace(_ changes: [ProjectReplace.Change], in doc: Document) -> ProjectReplace.Outcome {
        guard isUpToDate(doc) else { return .init(skipped: changes.map(\.match)) }
        guard doc.isDirty else {   // written as if it were closed, so the rest of the file stays as it is
            let outcome = ProjectReplace.write(changes, to: doc.path)
            if let after = outcome.record?.after { follow(doc, after) }
            return outcome
        }
        let outcome = ProjectReplace.apply(changes, to: Data(doc.text.utf8), path: doc.path)
        if let after = outcome.record?.after { change(doc, to: String(decoding: after, as: UTF8.self)) }
        return outcome
    }

    /// Takes in what another program wrote. False when the user has yet to choose between that and edits of their own,
    /// or the file is gone.
    private func isUpToDate(_ doc: Document) -> Bool {
        if doc.reloadFromDiskIfClean() { documentReloaded(doc) }
        return doc.diskConflict == nil && !noteConflict(doc) && FileManager.default.fileExists(atPath: doc.path)
    }

    /// With edits of the user's in it: they are saved together, or stay unsaved together.
    private func change(_ doc: Document, to text: String) {
        doc.change(to: text)
        if settings.autoSave { save(doc) }
    }

    private func follow(_ doc: Document, _ written: Data) {
        guard let text = Document.decode(written) else { return }
        doc.follow(text)
        documentSaved(doc)
    }

    private func undo(_ r: ProjectReplace.Record, in doc: Document) -> Bool {
        guard isUpToDate(doc) else { return false }
        guard doc.isDirty else {
            guard ProjectReplace.undo(r) else { return false }
            follow(doc, r.before)
            return true
        }
        guard let before = Document.decode(r.before), doc.text == Document.decode(r.after) else { return false }
        change(doc, to: before)
        return true
    }

    func undoReplace(_ records: [ProjectReplace.Record]) {
        var undone = 0, closed: [ProjectReplace.Record] = []
        for r in records {
            if let doc = openDocument(at: r.path) { undone += undo(r, in: doc) ? 1 : 0 } else { closed.append(r) }
        }
        let inEditors = undone, onDisk = closed
        func ended(_ written: Int) {
            if let first = records.first { agentFileSaved(first.path) }
            findPanel.undone(inEditors + written, of: records.count)
        }
        guard !onDisk.isEmpty else { return ended(0) }
        Task { ended(await Task.detached(priority: .userInitiated) { onDisk.count(where: ProjectReplace.undo) }.value) }
    }
}
