import AppKit
import MokaCore
import MokaLSP
import MokaIndex
import MokaGit
import MokaGitUI
import MokaEditor

/// Everything that belongs to one worktree (or to a plain, non-git project folder):
/// its open documents, language servers, symbol index and framework navigator.
@MainActor
final class WorktreeContext {
    let path: String
    var title: String
    var documents: [Document] = []
    var activeIndex: Int = -1
    var closedTabs: [String] = []
    /// How the editor is divided and which files each pane has, in tab order.
    var panes = PaneTabs()

    func documents(inPane p: Int) -> [Document] { panes.tabs(in: p).compactMap(document(for:)) }

    /// Makes `panes` hold exactly the open documents: closed ones leave (and their pane, when it was their only file),
    /// and a document no pane has yet joins the focused one.
    func syncPanes() {
        panes.keep(only: Set(documents.map(\.path)))
        for d in documents where !panes.isOpen(d.path) { panes.open(d.path, select: false) }
    }

    /// The active document follows the focused pane's tab.
    func activatePaneTab() {
        activeIndex = panes.current.flatMap { p in documents.firstIndex { $0.path == p } } ?? (documents.isEmpty ? -1 : 0)
    }

    /// Most-recently-used files (newest first) for ⌘E.
    var recentFiles: [String] = []

    func touchRecent(_ path: String) {
        recentFiles.removeAll { $0 == path }
        recentFiles.insert(path, at: 0)
        if recentFiles.count > 50 { recentFiles.removeLast() }
    }
    var expandedFolders: [String] = []
    var cursorOffsets: [String: Int] = [:]

    let lsp: LanguageServerManager
    let index: SymbolIndex?
    let navigator: FrameworkNavigator?
    var indexProgress: (done: Int, total: Int)?
    var indexReady = false
    var gitStatus: GitStatus?
    /// What Git is in the middle of, while there are conflicts.
    var gitOperation: GitOperation.Kind?

    // Navigation history (back/forward)
    var backStack: [(String, Int)] = []
    var forwardStack: [(String, Int)] = []

    private var fileListCache: Set<String>?
    /// Changes that arrived while the list was being walked, and which walk may store its result.
    private var fileListChanges: FileChanges = []
    private var fileListGeneration = 0
    private var fileListTask: Task<Set<String>, Never>?
    private var idleStopTask: Task<Void, Never>?
    /// Where the file watcher was when the user left for another worktree: it goes on from there on the way back.
    var lastFileEvent: FSEventStreamEventId?
    /// Files changed that nothing named, and it has not been looked at again since.
    var needsRescan = false

    init(path: String, title: String, settings: AppSettings, projectSettings: ProjectSettings, cacheDirectory: URL) {
        self.path = path
        self.title = title
        self.lsp = LanguageServerManager(rootPath: path, settings: settings, disabledPlugins: projectSettings.disabledPlugins)
        let enabled = settings.enabledPlugins.subtracting(projectSettings.disabledPlugins)
        self.index = enabled.contains(.symbolIndex)
            ? SymbolIndex(root: path, cacheDirectory: cacheDirectory, excludedFolders: settings.excludedFolders + projectSettings.excludedFolders)
            : nil
        self.navigator = enabled.contains(.frameworkNavigation) ? FrameworkNavigator(root: path) : nil
    }

    var activeDocument: Document? { documents.indices.contains(activeIndex) ? documents[activeIndex] : nil }

    func document(for path: String) -> Document? { documents.first { $0.path == path } }

    // MARK: File list for Go to File

    func invalidateFileList() {
        fileListCache = nil; fileListTask = nil; fileListChanges = []
        fileListGeneration += 1
    }

    /// Brings the list up to date with changed files (already without the excluded ones). Files written in place change
    /// nothing; only a folder that came or went needs a new walk.
    func updateFileList(_ changes: FileChanges) {
        if fileListTask != nil { fileListChanges.paths += changes.paths; fileListChanges.gone += changes.gone }
        guard var list = fileListCache else { return }
        fileListCache = nil   // changed in place, not copied
        for p in changes.gone where p.hasPrefix(path + "/") { list.remove(String(p.dropFirst(path.count + 1))) }
        var gone = 0
        for p in changes.paths where p.hasPrefix(path + "/") {
            let rel = String(p.dropFirst(path.count + 1))
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: p, isDirectory: &isDir) {
                if isDir.boolValue { return invalidateFileList() }
                list.insert(rel)
            } else if list.remove(rel) == nil {
                // Not a file we listed: a folder that went, or a temporary file that came and went.
                gone += 1
                if gone > 20 || list.contains(where: { $0.hasPrefix(rel + "/") }) { return invalidateFileList() }
            }
        }
        fileListCache = list
    }

    func fileList(excluded: [String]) async -> Set<String> {
        if let c = fileListCache { return c }
        if let t = fileListTask { return await t.value }
        let generation = fileListGeneration
        let root = path
        let ex = Set(excluded)
        let t = Task.detached(priority: .userInitiated) { () -> Set<String> in
            var out: Set<String> = []
            FileWalk.files(in: root, excluded: ex) { out.insert($0); return out.count <= 200_000 }
            return out
        }
        fileListTask = t
        let list = await t.value
        guard generation == fileListGeneration else { return list }   // walked before a change it may have missed
        fileListCache = list
        fileListTask = nil
        let missed = fileListChanges
        fileListChanges = []
        updateFileList(missed)
        return fileListCache ?? list
    }

    // MARK: Lifecycle

    func becameActive() {
        idleStopTask?.cancel()
        idleStopTask = nil
    }

    /// Language servers of background worktrees are stopped after a while to save memory.
    func becameInactive(stopAfter seconds: Double = 300) {
        idleStopTask?.cancel()
        idleStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.lsp.stopAll()
            self.documents.forEach { $0.lspOpened = false }
        }
    }

    func shutdown() async {
        idleStopTask?.cancel()
        await lsp.stopAll()
    }

    func snapshotState(terminalCount: Int) -> WorktreeState {
        var s = WorktreeState()
        s.openFiles = documents.map(\.path)
        s.activeFile = activeDocument?.path
        var offsets = cursorOffsets
        for d in documents { offsets[d.path] = d.editor.selectedRange.location }
        s.cursorOffsets = offsets.filter { s.openFiles.contains($0.key) }
        s.expandedFolders = expandedFolders
        s.terminalCount = terminalCount
        s.editorPanes = panes
        return s
    }
}
