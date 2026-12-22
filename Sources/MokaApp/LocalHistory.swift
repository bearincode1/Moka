import AppKit
import CryptoKit
import MokaCore
import MokaGitUI

/// PhpStorm-style Local History: every save keeps a snapshot (deduplicated, pruned after 14 days / 200 versions per file).
enum LocalHistory {
    static var baseURL: URL {
        AppEnvironment.sharedBase.appendingPathComponent("history", isDirectory: true)
    }

    private static func folder(for path: String) -> URL {
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return baseURL.appendingPathComponent(digest, isDirectory: true)
    }

    struct Version { let date: Date; let url: URL }

    private static let queue = DispatchQueue(label: "moka.local-history", qos: .utility)

    /// Keeps a version of a saved file, without making the save wait for it.
    static func record(path: String, text: String) { queue.async { write(path: path, text: text) } }

    /// Waits for the versions still being written (the app is quitting).
    static func flush() { queue.sync {} }

    private static func write(path: String, text: String) {
        let dir = folder(for: path)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let versions = stored(path: path)
        if let last = versions.first, let prev = try? String(contentsOf: last.url, encoding: .utf8), prev == text { return }
        let name = String(Int(Date().timeIntervalSince1970 * 1000)) + ".txt"
        try? text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        try? path.write(to: dir.appendingPathComponent("path"), atomically: true, encoding: .utf8)
        // prune
        let cutoff = Date().addingTimeInterval(-14 * 86400)
        for (i, v) in versions.enumerated() where i >= 199 || v.date < cutoff { try? fm.removeItem(at: v.url) }
    }

    /// Newest first.
    static func list(path: String) -> [Version] { queue.sync { stored(path: path) } }

    private static func stored(path: String) -> [Version] {
        let dir = folder(for: path)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return files.compactMap { f -> Version? in
            guard f.hasSuffix(".txt"), let ms = Double(f.dropLast(4)) else { return nil }
            return Version(date: Date(timeIntervalSince1970: ms / 1000), url: dir.appendingPathComponent(f))
        }.sorted { $0.date > $1.date }
    }
}

extension AppEnvironment {
    /// Non-isolated access to the support folder for background helpers.
    nonisolated static var sharedBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Moka", isDirectory: true)
    }
}

extension ProjectWindowController {
    @objc func showLocalHistory(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        let versions = LocalHistory.list(path: doc.path)
        guard !versions.isEmpty else {
            statusBar.progress.stringValue = "No local history yet for \(doc.name) (a version is kept on every save)"
            return
        }
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .medium
        let rel = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .none)
        _ = rel
        palette.showList(over: window, title: "Local History — \(doc.name)", items: versions.map { v in
            let ago = RelativeDateTimeFormatter().localizedString(for: v.date, relativeTo: Date())
            return PaletteItem(title: df.string(from: v.date), subtitle: "\(ago) · ↩ to compare with current", icon: "clock.arrow.circlepath") { [weak self] in
                guard let self, let old = try? String(contentsOf: v.url, encoding: .utf8) else { return }
                DiffWindow.show(title: "\(doc.name): local history", leftTitle: df.string(from: v.date), left: old,
                                rightTitle: "Current", right: doc.text, language: doc.language, settings: self.settings)
                self.offerRevert(doc, to: old, label: df.string(from: v.date))
            }
        })
    }

    private func offerRevert(_ doc: Document, to old: String, label: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let a = NSAlert()
            a.messageText = "Revert \(doc.name) to the version from \(label)?"
            a.informativeText = "The diff window shows what changes. The current content is kept in local history, so you can come back to it."
            a.addButton(withTitle: "Keep Current")
            a.addButton(withTitle: "Revert").hasDestructiveAction = true
            if a.runInStyle() == .alertSecondButtonReturn {
                LocalHistory.record(path: doc.path, text: doc.text)
                let tv = doc.editor.textView
                let all = NSRange(location: 0, length: (tv.string as NSString).length)
                if tv.shouldChangeText(in: all, replacementString: old) {
                    tv.textStorage?.replaceCharacters(in: all, with: old)
                    tv.didChangeText()
                }
            }
        }
    }

    /// ⌘E: recently opened files in this worktree (MRU), PhpStorm's most-used popup.
    @objc func recentFiles(_ sender: Any?) {
        let ctx = current!
        let paths = ctx.recentFiles.filter { FileManager.default.fileExists(atPath: $0) }
        let ordered = paths.count > 1 && paths.first == ctx.activeDocument?.path ? Array(paths.dropFirst()) + [paths[0]] : paths
        palette.showList(over: window, title: "Recent Files", items: ordered.map { p in
            PaletteItem(title: (p as NSString).lastPathComponent, subtitle: (relativePath(p) as NSString).deletingLastPathComponent,
                        icon: ctx.document(for: p) != nil ? "doc.text.fill" : "doc.text") { [weak self] in self?.openFile(p) }
        })
    }

    /// ⇧⌘E: recently edited locations.
    @objc func recentLocations(_ sender: Any?) {
        let ctx = current!
        palette.showList(over: window, title: "Recent Locations", items: ctx.backStack.reversed().prefix(40).map { entry in
            let (p, off) = entry
            let text = ctx.document(for: p)?.text ?? ""
            let line = text.position(ofUTF16Offset: off).line
            let preview = Self.line(line, ofFile: p, openDocs: ctx.documents).trimmingCharacters(in: .whitespaces)
            return PaletteItem(title: "\((p as NSString).lastPathComponent):\(line + 1)", subtitle: preview, icon: "mappin") { [weak self] in
                self?.openFile(p, line: line)
            }
        })
    }
}
