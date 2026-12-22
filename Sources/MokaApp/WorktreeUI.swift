import AppKit
import SwiftUI
import MokaCore
import MokaGit
import MokaGitUI

// MARK: - Switcher

extension ProjectWindowController {
    /// Switch to Worktree on a session or a run: files, editor, Git and terminal move to its worktree while the
    /// session or run stays on screen.
    func goToWorktree(_ rawPath: String) {
        let path = canonicalPath(rawPath)
        guard FileManager.default.fileExists(atPath: path) else { NSSound.beep(); return }
        switchToWorktree(path: path, focusEditor: false)
        // An open terminal may be on another session's worktree even when Moka is already on this one.
        if activeTool == .terminal { terminalPanel.show(worktreePath: path) }
        keepWorktreeAfterSideEditor()
        // A worktree made since the list was last read: its branch is the title, not its folder's name.
        guard let repo = repository, !knowsWorktree(path: path) else { return }
        Task {
            worktrees = (await self.loadWorktrees(repo)) ?? worktrees
            guard current.path == path else { return }
            current.title = title(forWorktree: path)
            updateWindowTitle()
        }
    }

    /// Finishing or deleting a session can remove the worktree Moka is on: back to the project's own folder then.
    func leaveRemovedWorktree() {
        guard let current, current.path != canonicalPath(project.rootPath),
              !FileManager.default.fileExists(atPath: current.path) else { return }
        switchToWorktree(path: canonicalPath(project.rootPath), focusEditor: false)
        keepWorktreeAfterSideEditor()
    }

    @objc func showWorktreeSwitcher(_ sender: Any?) {
        guard let repo = repository else { return }
        Task {
            worktrees = (await self.loadWorktrees(repo)) ?? worktrees
            // Gather status of every worktree (cheap: one `git status` each, in parallel).
            var statuses: [String: GitStatus] = [:]
            await withTaskGroup(of: (String, GitStatus?).self) { group in
                for wt in worktrees where !wt.isBare && !wt.isPrunable {
                    group.addTask { (wt.path, try? await repo.status(in: wt.path)) }
                }
                for await (p, s) in group { if let s { statuses[p] = s } }
            }
            presentWorktreeMenu(statuses: statuses)
        }
    }

    private func presentWorktreeMenu(statuses: [String: GitStatus]) {
        let menu = NSMenu()
        let header = NSMenuItem(title: "Worktrees of \(project.name)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for (i, wt) in worktrees.enumerated() where !wt.isBare {
            var detail: [String] = []
            if let st = statuses[wt.path] {
                if st.changedCount > 0 { detail.append("\(st.changedCount) changed") }
                if st.ahead > 0 { detail.append("↑\(st.ahead)") }
                if st.behind > 0 { detail.append("↓\(st.behind)") }
            }
            let running = terminalPanel.runningCount(for: wt.path)
            if running > 0 { detail.append("\(running) terminal\(running == 1 ? "" : "s")") }
            let dirtyTabs = contexts[wt.path]?.documents.filter(\.isDirty).count ?? 0
            if dirtyTabs > 0 { detail.append("\(dirtyTabs) unsaved") }
            if wt.isMain { detail.append("main checkout") }
            if wt.isPrunable { detail.append("missing") }

            let item = ClosureMenuItem(wt.displayName, key: i < 9 ? "\(i + 1)" : "") { [weak self] in
                self?.switchToWorktree(path: wt.path)
            }
            item.keyEquivalentModifierMask = [.command]
            item.state = wt.path == current.path ? .on : .off
            let title = NSMutableAttributedString(string: wt.displayName, attributes: [.font: UI.Font.ui(13)])
            if !detail.isEmpty {
                title.append(NSAttributedString(string: "   " + detail.joined(separator: " · "),
                                                attributes: [.font: UI.Font.ui(11), .foregroundColor: UI.secondaryText]))
            }
            item.attributedTitle = title
            item.toolTip = wt.path
            item.isEnabled = !wt.isPrunable
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("New Worktree…") { [weak self] in self?.newWorktree(nil) })

        let compare = NSMenuItem(title: "Compare Current File With", action: nil, keyEquivalent: "")
        let compareMenu = NSMenu()
        for wt in worktrees where wt.path != current.path && !wt.isBare {
            compareMenu.addItem(ClosureMenuItem(wt.displayName) { [weak self] in self?.compareActiveFile(with: wt) })
        }
        compare.submenu = compareMenu
        compare.isEnabled = current.activeDocument != nil && !compareMenu.items.isEmpty
        menu.addItem(compare)

        let remove = NSMenuItem(title: "Remove Worktree", action: nil, keyEquivalent: "")
        let removeMenu = NSMenu()
        for wt in worktrees where !wt.isMain && !wt.isBare {
            removeMenu.addItem(ClosureMenuItem(wt.displayName) { [weak self] in self?.removeWorktree(wt, status: statuses[wt.path]) })
        }
        remove.submenu = removeMenu
        remove.isEnabled = !removeMenu.items.isEmpty
        menu.addItem(remove)
        menu.addItem(ClosureMenuItem("Reveal Worktree in Finder") { [weak self] in
            guard let self else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: self.current.path)])
        })
        menu.addItem(ClosureMenuItem("Prune Stale Worktrees") { [weak self] in
            guard let self, let repo = self.repository else { return }
            Task { try? await repo.prune(); self.worktrees = (await self.loadWorktrees(repo)) ?? self.worktrees }
        })

        let anchor = worktreeButton.window != nil ? worktreeButton : (window?.contentView ?? NSView())
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }

    @objc func newWorktree(_ sender: Any?) {
        guard let repo = repository else { return }
        Task { [self] in
            let local = (try? await repo.localBranches()) ?? []
            let remote = (try? await repo.remoteBranches()) ?? []
            let currentBranch = await repo.currentBranch(in: current.path) ?? "HEAD"
            let model = NewWorktreeModel(repo: repo, settings: projectSettings, localBranches: local, remoteBranches: remote,
                                         base: currentBranch, usedBranches: Set(worktrees.compactMap(\.branch)))
            let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 470), styleMask: [.titled], backing: .buffered, defer: false)
            model.onCancel = { [weak self] in self?.window?.endSheet(sheet) }
            model.onCreate = { [weak self] request, copyFiles, setup, saveDefaults in
                guard let self else { return }
                self.window?.endSheet(sheet)
                self.createWorktree(request, copyFiles: copyFiles, setupCommand: setup, saveDefaults: saveDefaults)
            }
            sheet.contentViewController = NSHostingController(rootView: NewWorktreeView(model: model).font(Font(UI.Font.ui(UI.Font.base))))
            window?.beginSheet(sheet, completionHandler: nil)
        }
    }

    func createWorktree(_ request: WorktreeCreateRequest, copyFiles: [String], setupCommand: String?, saveDefaults: Bool) {
        guard let repo = repository else { return }
        var ps = projectSettings
        ps.worktreeCopyFiles = copyFiles
        ps.worktreeSetupCommand = setupCommand
        if saveDefaults {
            projectSettings = ps
            try? environment.store.saveProjectSettings(ps, root: project.rootPath)
        }
        statusBar.progress.stringValue = "Creating worktree…"
        statusBar.setBusy(true)
        Task {
            do {
                let wt = try await repo.createWorktree(request, settings: ps)
                _ = try? repo.copyUntrackedFiles(copyFiles, to: canonicalPath(wt.path))
                worktrees = (await self.loadWorktrees(repo)) ?? worktrees + [wt]
                statusBar.setBusy(false)
                statusBar.progress.stringValue = ""
                switchToWorktree(path: canonicalPath(wt.path))
                if let cmd = setupCommand, !cmd.trimmingCharacters(in: .whitespaces).isEmpty {
                    // Run setup visibly in the new worktree's terminal so the user can follow it.
                    setBottomTool(.terminal)
                    terminalPanel.show(worktreePath: canonicalPath(wt.path))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.terminalPanel.send(cmd + "\n") }
                }
            } catch {
                statusBar.setBusy(false)
                statusBar.progress.stringValue = ""
                NSAlert(error: error).runInStyle()
            }
        }
    }

    func removeWorktree(_ wt: Worktree, status: GitStatus?) {
        guard let repo = repository else { return }
        let a = NSAlert()
        a.messageText = "Remove worktree “\(wt.displayName)”?"
        var info = "The folder \(wt.path) will be deleted. The branch \(wt.branch ?? "") is kept."
        let dirty = (status?.changedCount ?? 0) > 0
        if dirty { info += "\n\n⚠︎ It has \(status!.changedCount) uncommitted change(s), which will be lost." }
        a.informativeText = info
        a.alertStyle = dirty ? .critical : .warning
        a.addButton(withTitle: dirty ? "Remove Anyway" : "Remove").hasDestructiveAction = true
        a.addButton(withTitle: "Cancel")
        guard a.runInStyle() == .alertFirstButtonReturn else { return }
        if let ctx = contexts[wt.path] {
            guard confirmClose(ctx.documents) else { return }
            Task { await ctx.shutdown() }
            contexts[wt.path] = nil
        }
        terminalPanel.terminateSessions(for: wt.path)
        if current.path == wt.path { switchToWorktree(path: worktrees.first(where: \.isMain)?.path ?? project.rootPath) }
        Task {
            do {
                try await repo.removeWorktree(path: wt.path, force: dirty)
                worktrees = (await self.loadWorktrees(repo)) ?? worktrees
                state.worktrees[wt.path] = nil
                scheduleStateSave()
            } catch {
                NSAlert(error: error).runInStyle()
            }
        }
    }

    @objc func compareWithWorktree(_ sender: Any?) {
        guard current.activeDocument != nil else { return }
        let others = worktrees.filter { $0.path != current.path && !$0.isBare }
        guard !others.isEmpty else { NSSound.beep(); return }
        palette.showList(over: window, title: "Compare Current File with Worktree", items: others.map { wt in
            PaletteItem(title: wt.displayName, subtitle: wt.path, icon: "arrow.left.arrow.right") { [weak self] in
                self?.compareActiveFile(with: wt)
            }
        })
    }

    func compareActiveFile(with wt: Worktree) {
        guard let doc = current.activeDocument else { return }
        let rel = relativePath(doc.path)
        let otherPath = wt.path + "/" + rel
        let other = contexts[wt.path]?.document(for: otherPath)?.text ?? Document.read(otherPath) ?? ""
        DiffWindow.show(title: "\(rel): \(wt.displayName) ↔ \(current.title)",
                        leftTitle: "\(wt.displayName)\(FileManager.default.fileExists(atPath: otherPath) ? "" : " (missing)")",
                        left: other, rightTitle: "\(current.title) (current)", right: doc.text,
                        language: doc.language, settings: settings)
    }
}

// MARK: - New worktree sheet

@MainActor
final class NewWorktreeModel: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable { case newBranch = "New branch", existing = "Existing branch", remote = "Remote branch"; var id: String { rawValue } }
    @Published var mode: Mode = .newBranch { didSet { updatePath() } }
    @Published var newName = "" { didSet { updatePath() } }
    @Published var base: String
    @Published var existing = "" { didSet { updatePath() } }
    @Published var remote = "" { didSet { updatePath() } }
    @Published var path = ""
    @Published var pathEdited = false
    @Published var copyFiles: String
    @Published var setup: String
    @Published var saveDefaults = true

    let localBranches: [String]
    let remoteBranches: [String]
    let availableLocal: [String]
    private let repo: GitRepository
    private let settings: ProjectSettings
    var onCreate: ((WorktreeCreateRequest, [String], String?, Bool) -> Void)?
    var onCancel: (() -> Void)?

    init(repo: GitRepository, settings: ProjectSettings, localBranches: [String], remoteBranches: [String], base: String, usedBranches: Set<String>) {
        self.repo = repo
        self.settings = settings
        self.localBranches = localBranches
        self.remoteBranches = remoteBranches
        self.availableLocal = localBranches.filter { !usedBranches.contains($0) }
        self.base = base
        self.copyFiles = settings.worktreeCopyFiles.joined(separator: ", ")
        self.setup = settings.worktreeSetupCommand ?? NewWorktreeModel.guessSetup(root: repo.mainWorktreePath)
        self.existing = availableLocal.first ?? ""
        self.remote = remoteBranches.first ?? ""
        updatePath()
    }

    static func guessSetup(root: String) -> String {
        var cmds: [String] = []
        let fm = FileManager.default
        if fm.fileExists(atPath: root + "/composer.json") { cmds.append("composer install") }
        if fm.fileExists(atPath: root + "/package-lock.json") { cmds.append("npm ci") }
        else if fm.fileExists(atPath: root + "/yarn.lock") { cmds.append("yarn install") }
        else if fm.fileExists(atPath: root + "/pnpm-lock.yaml") { cmds.append("pnpm install") }
        return cmds.joined(separator: " && ")
    }

    var branchName: String {
        switch mode {
        case .newBranch: return newName.trimmingCharacters(in: .whitespaces)
        case .existing: return existing
        case .remote: return remote.split(separator: "/", maxSplits: 1).last.map(String.init) ?? remote
        }
    }

    func updatePath() {
        guard !pathEdited, !branchName.isEmpty else { return }
        path = repo.defaultWorktreePath(branch: branchName, settings: settings)
    }

    var canCreate: Bool {
        guard !branchName.isEmpty, !path.isEmpty else { return false }
        if mode == .newBranch && localBranches.contains(branchName) { return false }
        return !FileManager.default.fileExists(atPath: path)
    }

    var validation: String? {
        if mode == .newBranch && localBranches.contains(branchName) { return "A branch named “\(branchName)” already exists." }
        if !path.isEmpty && FileManager.default.fileExists(atPath: path) { return "The folder already exists." }
        return nil
    }

    func create() {
        let m: WorktreeCreateRequest.Mode
        switch mode {
        case .newBranch: m = .newBranch(name: branchName, base: base.isEmpty ? "HEAD" : base)
        case .existing: m = .existingBranch(existing)
        case .remote: m = .remoteBranch(remote)
        }
        let files = copyFiles.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let s = setup.trimmingCharacters(in: .whitespaces)
        onCreate?(WorktreeCreateRequest(mode: m, path: path), files, s.isEmpty ? nil : s, saveDefaults)
    }
}

/// The New Worktree sheet, built from the form kit like every other sheet.
struct NewWorktreeView: View {
    @ObservedObject var model: NewWorktreeModel
    @Environment(\.colorScheme) private var scheme
    @State private var themeTick = 0

    private var chrome: ChromeTheme { _ = themeTick; return ThemeRegistry.shared.resolvedChrome(dark: scheme == .dark) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            DialogHeader(title: "New Worktree",
                         message: "Work on another branch side by side. It opens in this same window; switch with ⌃⌘T.")
            FieldSegments(titles: NewWorktreeModel.Mode.allCases.map(\.rawValue),
                          selection: NewWorktreeModel.Mode.allCases.firstIndex(of: model.mode) ?? 0) {
                model.mode = NewWorktreeModel.Mode.allCases[$0]
            }
            .frame(height: QuietSegmentedControl.height)

            switch model.mode {
            case .newBranch:
                HStack(alignment: .top, spacing: UI.Space.m) {
                    field("Branch name") { FieldText("feature/cart", text: $model.newName, label: "Branch name", focusOnAppear: true) }
                    field("Based on") { choice("Based on", Array(Set(model.localBranches + [model.base])).sorted(), $model.base) }
                }
            case .existing:
                field("Branch") { choice("Branch", model.availableLocal, $model.existing) }
            case .remote:
                field("Remote branch") { choice("Remote branch", model.remoteBranches, $model.remote) }
            }
            field("Folder") {
                HStack(spacing: UI.Space.s) {
                    FieldText("", text: Binding(get: { model.path }, set: { model.path = $0; model.pathEdited = true }), label: "Folder")
                    RoastButtonView(kind: .text(quiet: true), title: "Choose…") { chooseFolder() }
                }
            }
            field("Copy untracked files") { FieldText(".env, .env.local, auth.json", text: $model.copyFiles, label: "Copy untracked files") }
            field("Setup command") { FieldText("composer install && npm ci", text: $model.setup, label: "Setup command") }
            Toggle("Remember copy files & setup command for this project (.moka/project.json)", isOn: $model.saveDefaults)
                .font(Font(UI.Font.ui(13)))
                .foregroundStyle(Color(nsColor: chrome.text))

            if let v = model.validation {
                Text(v).font(Font(UI.Font.ui(13))).foregroundStyle(Color(nsColor: UI.Status.danger))
            }

            DialogFooter(confirm: "Create Worktree", canConfirm: model.canCreate,
                         onConfirm: { model.create() }, onCancel: { model.onCancel?() })
                .padding(.top, 8)
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 20)
        .frame(width: 560)
        .background(Color(nsColor: chrome.panel))
        .tint(Color(nsColor: chrome.accent))
        .onReceive(NotificationCenter.default.publisher(for: ThemeRegistry.didChange)) { _ in themeTick += 1 }
    }

    private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Font(UI.Font.ui(12, .medium))).foregroundStyle(Color(nsColor: chrome.secondaryText))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choice(_ label: String, _ items: [String], _ value: Binding<String>) -> some View {
        FieldChoice(titles: items, selection: items.firstIndex(of: value.wrappedValue) ?? 0, label: label) {
            if items.indices.contains($0) { value.wrappedValue = items[$0] }
        }
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        if p.runModal() == .OK, let u = p.url {
            model.path = u.appendingPathComponent(model.branchName.replacingOccurrences(of: "/", with: "-")).path
            model.pathEdited = true
        }
    }
}

// MARK: - New file templates

enum FileTemplates {
    /// PSR-4 aware PHP class skeleton based on composer.json autoload mapping.
    static func content(for path: String, root: String) -> String {
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        switch Language.detect(path: path) {
        case .php:
            let ns = psr4Namespace(for: path, root: root)
            let isClassName = name.first?.isUppercase == true && !name.contains(".")
            guard isClassName else { return "<?php\n\n" }
            let kind = name.hasSuffix("Interface") ? "interface" : (name.hasSuffix("Trait") ? "trait" : "class")
            let nsLine = ns.map { "namespace \($0);\n\n" } ?? ""
            return "<?php\n\ndeclare(strict_types=1);\n\n\(nsLine)\(kind) \(name)\n{\n}\n"
        case .python: return ""
        case .html: return "<!doctype html>\n<html lang=\"en\">\n<head>\n    <meta charset=\"utf-8\">\n    <title>\(name)</title>\n</head>\n<body>\n\n</body>\n</html>\n"
        default: return ""
        }
    }

    static func psr4Namespace(for path: String, root: String) -> String? {
        guard let data = FileManager.default.contents(atPath: root + "/composer.json"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let dir = (path as NSString).deletingLastPathComponent
        var best: (prefix: String, base: String)?
        for key in ["autoload", "autoload-dev"] {
            guard let psr4 = (json[key] as? [String: Any])?["psr-4"] as? [String: Any] else { continue }
            for (prefix, value) in psr4 {
                let dirs = (value as? [String]) ?? [(value as? String) ?? ""]
                for d in dirs {
                    let base = (root + "/" + d).replacingOccurrences(of: "//", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    let absBase = "/" + base
                    if (dir + "/").hasPrefix(absBase + "/") || dir == absBase, absBase.count > (best?.base.count ?? -1) {
                        best = (prefix, absBase)
                    }
                }
            }
        }
        guard let best else { return nil }
        let rest = dir.count > best.base.count ? String(dir.dropFirst(best.base.count + 1)) : ""
        let ns = best.prefix.trimmingCharacters(in: CharacterSet(charactersIn: "\\")) + (rest.isEmpty ? "" : "\\" + rest.replacingOccurrences(of: "/", with: "\\"))
        return ns.isEmpty ? nil : ns
    }
}
