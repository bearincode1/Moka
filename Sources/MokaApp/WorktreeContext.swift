import AppKit
import MokaCore
import MokaLSP
import MokaIndex
import MokaGit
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
    /// Split editor: pane index per open file (0 = first, 1 = second), focused pane and last active file per pane.
    var pane: [String: Int] = [:]
    var splitIsVertical = true
    var focusedPane = 0
    var paneActive: [Int: String] = [:]

    /// Files shown in both panes (primary view in `pane[path]`, clone view in the other).
    var mirrored: Set<String> = []

    func documents(inPane p: Int) -> [Document] {
        documents.filter { (pane[$0.path] ?? 0) == p || mirrored.contains($0.path) }
    }

    /// The view of `doc` that lives in pane `p`.
    func view(of doc: Document, inPane p: Int) -> CodeEditorView {
        if mirrored.contains(doc.path), (pane[doc.path] ?? 0) != p, let c = doc.clone { return c }
        return doc.editor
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

    // Navigation history (back/forward)
    var backStack: [(String, Int)] = []
    var forwardStack: [(String, Int)] = []

    private var fileListCache: [String]?
    private var fileListTask: Task<[String], Never>?
    private var idleStopTask: Task<Void, Never>?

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

    func invalidateFileList() { fileListCache = nil; fileListTask = nil }

    func fileList(excluded: [String]) async -> [String] {
        if let c = fileListCache { return c }
        if let t = fileListTask { return await t.value }
        let root = path
        let ex = Set(excluded)
        let t = Task.detached(priority: .userInitiated) { () -> [String] in
            var out: [String] = []
            let fm = FileManager.default
            guard let en = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isRegularFileKey],
                                         options: [], errorHandler: nil) else { return [] }
            let prefix = root.count + 1
            while let url = en.nextObject() as? URL {
                let p = url.path
                let name = url.lastPathComponent
                let rel = p.count > prefix ? String(p.dropFirst(prefix)) : name
                if ex.contains(name) || ex.contains(rel) { en.skipDescendants(); continue }
                if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { out.append(rel) }
                if out.count > 200_000 { break }
            }
            return out
        }
        fileListTask = t
        let list = await t.value
        fileListCache = list
        fileListTask = nil
        return list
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
        return s
    }
}
