import AppKit
import MokaCore
import MokaAgents

/// Something of a schema whose CREATE statement can be shown.
enum SchemaObject: Hashable {
    case table(String), routine(RoutineInfo), trigger(String)
    var name: String {
        switch self {
        case .table(let n), .trigger(let n): return n
        case .routine(let r): return r.name
        }
    }
}

/// The CREATE statement of a table, view, routine or trigger, in a read-only SQL editor.
@MainActor
final class DefinitionView: NSView, DatabaseTabContent {
    struct Source: Hashable { var connection: UUID; var database: String; var object: SchemaObject }
    let source: Source
    private let service: DatabaseService
    private let editor: SQLEditorHost
    private let statusLabel = NSTextField(labelWithString: "")
    private lazy var refreshButton = FolioIconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: #selector(load))
    private lazy var copyButton = FolioIconButton(symbol: "doc.on.doc", tip: "Copy All", target: self, action: #selector(copyAll))
    private lazy var consoleButton = FolioIconButton(symbol: "terminal", tip: "Edit in a Console", target: self, action: #selector(openInConsole))
    private var loading: Task<Void, Never>?
    private var loadedOnce = false

    var onTitleChange: ((String) -> Void)?
    var onSelectionChange: (() -> Void)?
    var handlesKeyboardShortcuts: (() -> Bool)?
    var onOpenConsole: ((String) -> Void)?

    var title: String { "\(source.object.name) · DDL" }
    var tabSymbol: String { "doc.plaintext" }
    var connectionID: UUID? { source.connection }
    var selectionAttachment: Attachment? { nil }
    var losesWorkOnDisconnect: Bool { false }

    init(service: DatabaseService, settings: AppSettings, source: Source) {
        self.service = service
        self.source = source
        editor = ConsoleView.makeEditor(settings: settings)
        super.init(frame: .zero)
        editor.sqlTextView.isEditable = false
        statusLabel.font = UI.Font.ui(12)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [refreshButton, copyButton, consoleButton, statusLabel])
        header.orientation = .horizontal
        header.spacing = 4
        header.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        header.setClippingResistancePriority(.defaultLow, for: .horizontal)
        let box = ThemedView()
        box.bottomBorder = true
        box.addSubview(header)
        addSubview(box); addSubview(editor)
        for v in [header, box, editor] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: box.leadingAnchor), header.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor),
            header.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            box.topAnchor.constraint(equalTo: topAnchor), box.leadingAnchor.constraint(equalTo: leadingAnchor), box.trailingAnchor.constraint(equalTo: trailingAnchor),
            box.heightAnchor.constraint(equalToConstant: FolioTool.tabHeaderHeight),
            editor.topAnchor.constraint(equalTo: box.bottomAnchor), editor.bottomAnchor.constraint(equalTo: bottomAnchor),
            editor.leadingAnchor.constraint(equalTo: leadingAnchor), editor.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func shown() { if !loadedOnce { load() } }

    @objc private func load() {
        loadedOnce = true
        loading?.cancel()
        setStatus("Loading…")
        loading = Task { [weak self, source, service] in
            do {
                let conn = try await service.connection(for: source.connection)
                let text: String
                switch source.object {
                case .table(let t): text = try await conn.createStatement(of: t, in: source.database)
                case .routine(let r): text = try await conn.definition(of: r, in: source.database)
                case .trigger(let t): text = try await conn.definition(ofTrigger: t, in: source.database)
                }
                guard !Task.isCancelled, let self else { return }
                self.editor.sqlText = text
                self.setStatus(text.isEmpty ? "The server gave no definition." : "")
            } catch {
                guard !Task.isCancelled else { return }
                self?.setStatus(error.localizedDescription, error: true)
            }
        }
    }

    private func setStatus(_ s: String, error: Bool = false) {
        statusLabel.stringValue = s
        statusLabel.toolTip = s
        statusLabel.textColor = error ? DBChrome.poppy : DBChrome.secondary
    }

    @objc private func copyAll() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(editor.sqlText, forType: .string)
    }

    /// The text as a script a console can run: a routine's body has `;` of its own.
    @objc private func openInConsole() {
        switch source.object {
        case .table: onOpenConsole?(editor.sqlText + ";\n")
        case .routine, .trigger: onOpenConsole?("DELIMITER //\n" + editor.sqlText + "//\nDELIMITER ;\n")
        }
    }

    func applySettings(_ s: AppSettings) { editor.applySettings(s) }
    func focusContent() { editor.focusEditor() }
    func reloadConnections() {}
    func refreshSchema() {}
    func saveNow() {}
    func unfinishedWork() -> [String] { [] }
    func confirmClose() async -> Bool { true }
    func endSession() async { loading?.cancel() }

    var textForTesting: String { editor.sqlText }
    var statusForTesting: String { statusLabel.stringValue }
    func waitForTesting() async { await loading?.value }
    func openInConsoleForTesting() { openInConsole() }
}
