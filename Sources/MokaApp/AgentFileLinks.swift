import AppKit
import MokaAgents
import MokaCore

/// File links in agents' text. Agents shorten paths ("Service.php:302"), and a session's worktree may be gone, so a
/// link whose file is not there is looked for before giving up; the conversation stays on screen until there is
/// something to show in its place.
extension ProjectWindowController {
    /// Opens a file (1-based line) from an agent, switching to the worktree that contains it.
    @discardableResult
    func openAgentFile(_ rawPath: String, line: Int) -> Task<Void, Never> {
        linkNotice = nil
        let path = canonicalPath(rawPath)
        if showLinkedItem(path, line: line) { return Task {} }
        return Task { @MainActor in await findLinkedFile(path, line: line) }
    }

    /// Opens an existing file in the editor, or shows what the editor cannot; false when nothing is at `path`.
    private func showLinkedItem(_ path: String, line: Int) -> Bool {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { return false }
        if isFolder.boolValue { revealLinkedItem(path); return true }
        // Not text (an image, a PDF, a program): another app's, so the conversation stays. A link never runs a program.
        let head = (try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)))?.readData(ofLength: 8000) ?? Data()
        if head.contains(0) {
            if FileManager.default.isExecutableFile(atPath: path) { revealLinkedItem(path) }
            else { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            return true
        }
        let roots = linkRoots
        if let wt = roots.filter({ path.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }), wt != canonicalPath(current.path) {
            switchToWorktree(path: wt)
        }
        openFile(path, line: max(0, line - 1))
        return true
    }

    /// The project, its worktrees and the sessions' worktrees, removed ones included.
    private var linkRoots: [String] {
        ([project.rootPath] + worktrees.map(\.path) + (agentManager?.sessions.map(\.worktreePath) ?? [])).map(canonicalPath)
    }

    private func findLinkedFile(_ path: String, line: Int) async {
        let name = (path as NSString).lastPathComponent
        guard let root = linkRoots.filter({ path.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) else {
            return showLinkNotice("\(name) was not found at \((path as NSString).abbreviatingWithTildeInPath).")
        }
        let relative = String(path.dropFirst(root.count + 1))
        let removed = !FileManager.default.fileExists(atPath: root)
        let base = removed ? canonicalPath(project.rootPath) : root
        let notice = removed ? "The session's worktree was removed: this is the project's \(name), which may differ." : nil
        func show(_ found: String) {
            if showLinkedItem(base + "/" + found, line: line), let notice { showLinkNotice(notice) }
        }
        if removed, FileManager.default.fileExists(atPath: base + "/" + relative) { return show(relative) }
        // A file only the session had: its kept history still shows it.
        if removed, let s = agentManager?.sessions.first(where: { canonicalPath($0.worktreePath) == root && $0.historyFiles?.contains { $0.path == relative } == true }),
           let file = s.historyFiles?.first(where: { $0.path == relative }) {
            return openSessionHistoryFile(s.id, file)
        }
        let listed = (try? await Shell.output("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd: base)) ?? ""
        let matches = Set(listed.split(separator: "\0").map(String.init)).filter {
            $0.hasSuffix("/" + relative) && FileManager.default.fileExists(atPath: base + "/" + $0)
        }.sorted()
        switch matches.count {
        case 0: showLinkNotice("\(relative) was not found in \((base as NSString).lastPathComponent).")
        case 1: show(matches[0])
        default:
            if let chooseLinkedFile { chooseLinkedFile(matches, show) } else { LinkedFileMenu.pop(matches, show) }
        }
    }

    /// A short message at the mouse, where the link was clicked; it goes away with the next click.
    private func showLinkNotice(_ text: String) {
        linkNotice = text
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: text])
        guard let window, window.isVisible, let view = window.contentView else { return }
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = UI.Font.ui(UI.Font.body)
        label.preferredMaxLayoutWidth = 300
        label.translatesAutoresizingMaskIntoConstraints = false
        let content = NSViewController()
        content.view = NSView()
        content.view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: content.view.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: content.view.trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: content.view.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: content.view.bottomAnchor, constant: -10),
        ])
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = content
        let mouse = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let at = view.bounds.contains(mouse) ? mouse : NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        popover.show(relativeTo: NSRect(x: at.x - 1, y: at.y - 1, width: 2, height: 2), of: view, preferredEdge: .maxY)
    }
}

/// The files a shortened path can mean, as a menu at the mouse.
@MainActor private final class LinkedFileMenu: NSObject {
    private var picked: String?

    static func pop(_ paths: [String], _ pick: (String) -> Void) {
        let target = LinkedFileMenu()
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: "Which file?"))
        for p in paths {
            let item = NSMenuItem(title: p, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = target
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)   // returns once the menu closed
        if let p = target.picked { pick(p) }
    }

    @objc private func choose(_ item: NSMenuItem) { picked = item.title }
}
