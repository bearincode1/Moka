import AppKit
import MokaCore

/// A node in the project tree. Children are loaded lazily on expand.
final class FileNode: NSObject {
    let path: String
    let name: String
    let isDirectory: Bool
    weak var parent: FileNode?
    var children: [FileNode]?
    var gitStatus: String?   // single-letter marker

    init(path: String, isDirectory: Bool, parent: FileNode?) {
        self.path = path
        self.name = (path as NSString).lastPathComponent
        self.isDirectory = isDirectory
        self.parent = parent
    }

    func loadChildren(excluded: Set<String>, root: String) {
        guard isDirectory else { return }
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: path)) ?? []
        var dirs: [FileNode] = [], files: [FileNode] = []
        var previous: [String: FileNode] = [:]
        for c in children ?? [] { previous[c.path] = c }
        for n in names {
            if n == ".DS_Store" || excluded.contains(n) { continue }
            let p = (path as NSString).appendingPathComponent(n)
            let rel = String(p.dropFirst(root.count + 1))
            if excluded.contains(rel) { continue }
            var isDir: ObjCBool = false
            fm.fileExists(atPath: p, isDirectory: &isDir)
            let node = FileNode(path: p, isDirectory: isDir.boolValue, parent: self)
            // Keep previously loaded subtrees when refreshing.
            if let old = previous[p], old.isDirectory == node.isDirectory {
                node.children = old.children
            }
            if isDir.boolValue { dirs.append(node) } else { files.append(node) }
        }
        let cmp: (FileNode, FileNode) -> Bool = { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        children = dirs.sorted(by: cmp) + files.sorted(by: cmp)
    }
}

@MainActor
protocol FileTreeDelegate: AnyObject {
    func fileTree(_ tree: FileTreeView, open path: String)
    func fileTree(_ tree: FileTreeView, openTerminalAt path: String)
    func fileTreeDidChangeFiles(_ tree: FileTreeView)
}

/// Sidebar outline of the active worktree.
@MainActor
final class FileTreeView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    weak var delegate: FileTreeDelegate?
    private let outline = OverflowOutlineView()
    private let scroll = NSScrollView()
    let structurePanel = StructurePanel()
    private let structureButton = NSButton(title: "Structure", target: nil, action: nil)
    private lazy var collapsedStructureHeight = structurePanel.heightAnchor.constraint(equalToConstant: 0)
    var onToggleStructure: (() -> Void)?
    /// "Add to Agent Context" on files and folders; nil (Agents off) leaves the item out.
    var onAddToAgentContext: (([String]) -> Void)?
    var structureExpanded: Bool { !structurePanel.isHidden }
    private let header = NSTextField(labelWithString: "")
    private(set) var root: FileNode?
    private var excluded: Set<String> = []
    private var iconCache: [String: NSImage] = [:]
    var gitStatuses: [String: String] = [:] { didSet { outline.reloadData() } } // abs path -> marker
    private var themeToken: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        header.font = UI.Font.ui(UI.Font.base, .semibold)
        header.textColor = .labelColor
        header.lineBreakMode = .byTruncatingMiddle
        header.translatesAutoresizingMaskIntoConstraints = false
        header.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(header)
        themeToken = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRoastHeader() }
        }

        let col = NSTableColumn(identifier: .init("name"))
        col.isEditable = true
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.rowHeight = 30   // Folio II file rows
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.action = #selector(clicked)
        outline.autosaveExpandedItems = false
        outline.indentationPerLevel = 14
        outline.registerForDraggedTypes([.fileURL])
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        // Long names run past the panel edge and scroll sideways (cell: 2 + icon 22 + 4 + name + 2), measured in
        // the medium face so a selected (medium) name fits too.
        let nameFont = UI.Font.ui(14, .medium)
        outline.rowContentWidth = { [unowned outline] row in
            guard let node = outline.item(atRow: row) as? FileNode else { return 0 }
            return 30 + OverflowOutlineView.labelWidth(NSAttributedString(string: node.name, attributes: [.font: nameFont]))
        }

        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let separator = ThemedView()
        separator.fill = { $0.hairline }
        structureButton.isBordered = false
        structureButton.alignment = .left
        structureButton.imagePosition = .imageLeading
        structureButton.font = UI.Font.ui(UI.Font.base, .semibold)
        structureButton.target = self
        structureButton.action = #selector(toggleStructure)
        for view in [separator, structureButton, structurePanel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let expandedHeight = structurePanel.heightAnchor.constraint(equalTo: heightAnchor, multiplier: 0.32)
        expandedHeight.priority = .defaultHigh
        expandedHeight.isActive = true
        setStructureExpanded(false)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: separator.topAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            structureButton.topAnchor.constraint(equalTo: separator.bottomAnchor),
            structureButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            structureButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            structureButton.heightAnchor.constraint(equalToConstant: UI.Control.header),
            structurePanel.topAnchor.constraint(equalTo: structureButton.bottomAnchor),
            structurePanel.leadingAnchor.constraint(equalTo: leadingAnchor),
            structurePanel.trailingAnchor.constraint(equalTo: trailingAnchor),
            structurePanel.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refreshRoastHeader()
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let themeToken { NotificationCenter.default.removeObserver(themeToken) } }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refreshRoastHeader() }

    /// The tree's root line: the project folder in the quiet ink (the panel title above already says "Project").
    func refreshRoastHeader() {
        header.font = UI.Font.ui(12, .medium)
        header.textColor = ChromeTheme.current(for: self).mutedText
        structureButton.font = UI.Font.heading(17)
        structureButton.contentTintColor = ChromeTheme.current(for: self).text
        iconCache = [:]
    }
    var headerFontForTesting: NSFont { header.font ?? UI.Font.ui(UI.Font.base) }
    var outlineForTesting: NSOutlineView { outline }

    @objc private func toggleStructure() { onToggleStructure?() }

    func setStructureExpanded(_ expanded: Bool) {
        collapsedStructureHeight.isActive = !expanded
        structurePanel.isHidden = !expanded
        structureButton.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        structureButton.toolTip = expanded ? "Collapse Structure (⌘7)" : "Expand Structure (⌘7)"
        structureButton.setAccessibilityExpanded(expanded)
    }

    func setRoot(path: String, title: String, excluded: [String], expanded: [String]) {
        self.excluded = Set(excluded)
        header.stringValue = (path as NSString).lastPathComponent + (title == (path as NSString).lastPathComponent ? "" : "  [\(title)]")
        let node = FileNode(path: path, isDirectory: true, parent: nil)
        node.loadChildren(excluded: self.excluded, root: path)
        root = node
        outline.reloadData()
        restoreExpanded(expanded)
    }

    var expandedPaths: [String] {
        var result: [String] = []
        for row in 0..<outline.numberOfRows {
            if let n = outline.item(atRow: row) as? FileNode, n.isDirectory, outline.isItemExpanded(n) { result.append(n.path) }
        }
        return result
    }

    private func restoreExpanded(_ paths: [String]) {
        for p in paths.sorted(by: { $0.count < $1.count }) {
            if let node = find(path: p) { outline.expandItem(node) }
        }
    }

    /// Finds the node for a path without loading anything; nil if any directory on the way isn't loaded.
    func loadedNode(path: String) -> FileNode? {
        guard let root, path.hasPrefix(root.path) else { return nil }
        if path == root.path { return root }
        var current = root
        for comp in path.dropFirst(root.path.count + 1).split(separator: "/") {
            guard let next = current.children?.first(where: { $0.name == comp }) else { return nil }
            current = next
        }
        return current
    }

    /// Finds (loading as needed) the node for a path.
    func find(path: String) -> FileNode? {
        guard let root, path.hasPrefix(root.path) else { return nil }
        if path == root.path { return root }
        let rel = path.dropFirst(root.path.count + 1).split(separator: "/")
        var current = root
        for comp in rel {
            if current.children == nil { current.loadChildren(excluded: excluded, root: root.path) }
            guard let next = current.children?.first(where: { $0.name == comp }) else { return nil }
            current = next
        }
        return current
    }

    func reveal(path: String) {
        guard let node = find(path: path) else { return }
        var chain: [FileNode] = []
        var p = node.parent
        while let x = p, x !== root { chain.insert(x, at: 0); p = x.parent }
        chain.forEach { outline.expandItem($0) }
        let row = outline.row(forItem: node)
        if row >= 0 {
            outline.selectRowIndexes([row], byExtendingSelection: false)
            outline.scrollRowToVisible(row)
        }
    }

    /// Refreshes directories touched by file-system events, keeping expansion.
    /// Only directories that are already loaded are refreshed: an event deep inside a folder the
    /// user never expanded must not load that folder's whole chain (build output streams thousands).
    func refresh(changedPaths: [String]) {
        guard let root else { return }
        let dirs = Set(changedPaths.map { ($0 as NSString).deletingLastPathComponent })
        var touched = false
        for d in dirs {
            if let node = loadedNode(path: d), node.children != nil {
                let expanded = expandedPaths
                node.loadChildren(excluded: excluded, root: root.path)
                outline.reloadItem(node === root ? nil : node, reloadChildren: true)
                restoreExpanded(expanded)
                touched = true
            }
        }
        if touched { delegate?.fileTreeDidChangeFiles(self) }
    }

    func focus() { window?.makeFirstResponder(outline) }

    private var selectedNode: FileNode? {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        return row >= 0 ? outline.item(atRow: row) as? FileNode : nil
    }

    @objc private func clicked() {
        guard let n = selectedNode, !n.isDirectory, outline.clickedRow >= 0 else { return }
        delegate?.fileTree(self, open: n.path)
    }

    @objc private func doubleClicked() {
        guard let n = selectedNode else { return }
        if n.isDirectory {
            outline.isItemExpanded(n) ? outline.collapseItem(n) : outline.expandItem(n)
        } else {
            delegate?.fileTree(self, open: n.path)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36, let n = selectedNode, !n.isDirectory { delegate?.fileTree(self, open: n.path); return }
        super.keyDown(with: event)
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = (item as? FileNode) ?? root else { return 0 }
        if node.children == nil { node.loadChildren(excluded: excluded, root: root?.path ?? node.path) }
        return node.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let node = (item as? FileNode) ?? root!
        return node.children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileNode)?.isDirectory ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { FlatRowView() }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileNode else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let iv = NSImageView()
            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byClipping
            tf.font = UI.Font.ui(14)
            iv.translatesAutoresizingMaskIntoConstraints = false
            tf.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(iv); c.addSubview(tf)
            c.imageView = iv; c.textField = tf
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 22), iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 4),
                tf.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -2),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        cell.textField?.stringValue = node.name
        cell.imageView?.image = icon(for: node)
        cell.imageView?.contentTintColor = UI.dynamic { $0.secondaryText }
        let selected = outlineView.selectedRowIndexes.contains(outlineView.row(forItem: node))
        switch gitStatuses[node.path] {
        case "M": cell.textField?.textColor = UI.dynamic { $0.lagoon }
        case "A", "?": cell.textField?.textColor = UI.dynamic { $0.meadow }
        case "D": cell.textField?.textColor = UI.dynamic { $0.poppy }
        case "C": cell.textField?.textColor = UI.dynamic { $0.tangerine }
        default: cell.textField?.textColor = selected ? UI.dynamic { $0.accent }
            : node.name.hasPrefix(".") ? UI.dynamic { $0.secondaryText } : UI.dynamic { $0.text }
        }
        cell.textField?.font = UI.Font.ui(14, selected ? .medium : .regular)
        return cell
    }

    /// Folio II: folders draw the line folder glyph; files with a language draw its short italic mono tag ("php")
    /// in the dim ink; the rest the line document glyph. Glyphs are templates tinted by the cell.
    private func icon(for node: FileNode) -> NSImage {
        let tag = node.isDirectory ? nil : TabItemView.shortTag(for: node.path)
        let key = node.isDirectory ? "/dir" : (tag ?? "/doc")
        if let i = iconCache[key] { return i }
        let img: NSImage
        if let tag {
            let font = NSFontManager.shared.convert(UI.Font.monoUI(10), toHaveTrait: .italicFontMask)
            img = NSImage(size: NSSize(width: 22, height: 16), flipped: false) { r in
                let s = NSAttributedString(string: tag, attributes: [.font: font, .foregroundColor: UI.dynamic { $0.mutedText }])
                let size = s.size()
                s.draw(at: NSPoint(x: max(0, r.width - size.width), y: (r.height - size.height) / 2))
                return true
            }
        } else {
            img = FolioIcons.image(node.isDirectory ? "folder" : "doc", size: 16) ?? NSImage()
        }
        iconCache[key] = img
        return img
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        // The selected file's name takes the accent ink and a medium weight.
        let rows = IndexSet(integersIn: 0..<outline.numberOfRows)
        outline.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) { fillMenu(menu, for: selectedNode ?? root) }

    private func fillMenu(_ menu: NSMenu, for node: FileNode?) {
        menu.removeAllItems()
        guard let node else { return }
        func add(_ title: String, _ sel: Selector) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = self
            i.representedObject = node
            menu.addItem(i)
        }
        add("New File…", #selector(newFile(_:)))
        add("New Folder…", #selector(newFolder(_:)))
        menu.addItem(.separator())
        if node !== root {
            add("Rename…", #selector(rename(_:)))
            add("Move to Trash", #selector(trash(_:)))
            menu.addItem(.separator())
        }
        add("Copy Path", #selector(copyPath(_:)))
        add("Copy Relative Path", #selector(copyRelativePath(_:)))
        add("Reveal in Finder", #selector(revealInFinder(_:)))
        add("Open in Terminal", #selector(openInTerminal(_:)))
        if onAddToAgentContext != nil, node !== root {
            menu.addItem(.separator())
            add("Add to Agent Context", #selector(addToAgentContext(_:)))
        }
    }

    /// The clicked node, or every selected one when the click is inside the selection.
    @objc private func addToAgentContext(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FileNode else { return }
        let selected = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? FileNode }
        let nodes = selected.contains(node) ? selected : [node]
        onAddToAgentContext?(nodes.map(\.path))
    }

    /// Files drag out as file URLs (onto an agent composer, or anywhere that takes files).
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        (item as? FileNode).map { NSURL(fileURLWithPath: $0.path) }
    }
    func pasteboardWriterForTesting(_ node: FileNode) -> NSPasteboardWriting? { outlineView(outline, pasteboardWriterForItem: node) }
    func menuTitlesForTesting(_ node: FileNode) -> [String] {
        let m = NSMenu()
        fillMenu(m, for: node)
        return m.items.map(\.title)
    }

    private func directory(of node: FileNode) -> String { node.isDirectory ? node.path : (node.path as NSString).deletingLastPathComponent }

    private func prompt(_ title: String, initial: String = "") -> String? {
        guard let r = FormPanel(title: title, fields: [.text(initial: initial)]).runModal() else { return nil }
        let v = r[0].trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
    }

    @objc func newFile(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FileNode,
              let name = prompt("New file name (sub/dirs allowed)") else { return }
        let path = (directory(of: node) as NSString).appendingPathComponent(name)
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data())
        refresh(changedPaths: [path])
        delegate?.fileTree(self, open: path)
    }

    @objc func newFolder(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FileNode, let name = prompt("New folder name") else { return }
        let path = (directory(of: node) as NSString).appendingPathComponent(name)
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        refresh(changedPaths: [path])
    }

    @objc func rename(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FileNode, let name = prompt("Rename", initial: node.name) else { return }
        let dest = ((node.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
        do { try FileManager.default.moveItem(atPath: node.path, toPath: dest) } catch { NSAlert(error: error).runModal() }
        refresh(changedPaths: [node.path, dest])
    }

    @objc func trash(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FileNode else { return }
        let a = NSAlert()
        a.messageText = "Move “\(node.name)” to the Trash?"
        a.addButton(withTitle: "Move to Trash"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        do { try FileManager.default.trashItem(at: URL(fileURLWithPath: node.path), resultingItemURL: nil) } catch { NSAlert(error: error).runModal() }
        refresh(changedPaths: [node.path])
    }

    @objc func copyPath(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FileNode else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(node.path, forType: .string)
    }

    @objc func copyRelativePath(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FileNode, let root else { return }
        let rel = node.path == root.path ? "." : String(node.path.dropFirst(root.path.count + 1))
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(rel, forType: .string)
    }

    @objc func revealInFinder(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FileNode else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.path)])
    }

    @objc func openInTerminal(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? FileNode else { return }
        delegate?.fileTree(self, openTerminalAt: directory(of: node))
    }
}
