import AppKit
import UniformTypeIdentifiers
import MokaCore

struct TurnFile: Equatable {
    var path: String
    var added: Int
}

/// File-type icons for file lists (transcript cards, session tree), cached by extension.
@MainActor enum FileIcons {
    private static var cache: [String: NSImage] = [:]
    static func icon(for path: String, size: CGFloat = 14) -> NSImage {
        let ext = (path as NSString).pathExtension.lowercased()
        let key = "\(ext)@\(size)"
        if let i = cache[key] { return i }
        let type = UTType(filenameExtension: ext) ?? .data
        let img = (NSWorkspace.shared.icon(for: type).copy() as? NSImage) ?? NSImage()
        img.size = NSSize(width: size, height: size)
        cache[key] = img
        return img
    }
}

@MainActor final class TurnFileRow: ClickRow {}

/// "N files changed · Since last turn": the files the agent edited during a turn with `+n` counts, collapsed after four,
/// and an "All Changes" button that opens the review.
@MainActor final class TurnSummaryView: CardView {
    static let collapsedCount = 4
    private let title = NSTextField(labelWithString: "")
    private let allChanges: NSButton
    private let roast: Bool
    private let list = NSStackView()
    private let more = NSButton(title: "", target: nil, action: nil)
    private var expanded = false
    private var files: [TurnFile] = []
    private var ctx: TranscriptContext?
    private var moreHidden: NSLayoutConstraint!
    private var moreShown: [NSLayoutConstraint] = []

    /// `roast`: the card sits on `fill` with a hairline rim and a text button (radius 16), under a Roast theme.
    init(roast: Bool = false) {
        self.roast = roast
        allChanges = roast ? RoastButton(kind: .text(quiet: true), title: "All Changes", target: nil, action: nil)
                           : FlatButton(title: "All Changes", style: .secondary, size: .small, target: nil, action: nil)
        super.init(frame: .zero)
        fillColor = roast ? { $0.fill } : { $0.editor }
        layer?.cornerRadius = roast ? 16 : UI.Radius.large
        if roast { layer?.cornerCurve = .continuous }
        title.translatesAutoresizingMaskIntoConstraints = false
        // The title gives way in a narrow pane (it truncates) so the row never sets the pane's minimum width.
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        allChanges.target = self; allChanges.action = #selector(openReview)
        allChanges.translatesAutoresizingMaskIntoConstraints = false
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 5
        list.translatesAutoresizingMaskIntoConstraints = false
        more.isBordered = false
        more.target = self; more.action = #selector(toggle)
        more.translatesAutoresizingMaskIntoConstraints = false
        for v in [title, allChanges, list, more] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), title.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            allChanges.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), allChanges.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: allChanges.leadingAnchor, constant: -8),
            list.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), list.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            list.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 12),
            more.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])
        moreShown = [more.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 4), more.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)]
        moreHidden = list.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func refresh() {
        super.refresh()
        let t = ChromeTheme.current(for: self)
        layer?.borderColor = (roast ? t.rim : t.border).cgColor
    }

    var rowCount: Int { list.arrangedSubviews.count }
    var titleText: String { title.stringValue }
    var showMoreTitle: String? { more.isHidden ? nil : more.title }
    func toggleForTesting() { toggle() }

    func configure(files: [TurnFile], context: TranscriptContext) {
        self.files = files; ctx = context
        render()
    }

    private func render() {
        guard let context = ctx else { return }
        let n = files.count
        let t = NSMutableAttributedString(string: "\(n) file\(n == 1 ? "" : "s") changed", attributes: [.font: roast ? UI.Font.ui(13, .medium) : UI.Font.ui(UI.Font.base, .medium), .foregroundColor: TX.text])
        t.append(NSAttributedString(string: "  ·  Since last turn", attributes: [.font: roast ? UI.Font.ui(12) : UI.Font.ui(UI.Font.body), .foregroundColor: TX.secondary]))
        title.attributedStringValue = t
        list.arrangedSubviews.forEach { list.removeArrangedSubview($0); $0.removeFromSuperview() }
        let shown = expanded ? files : Array(files.prefix(Self.collapsedCount))
        for f in shown {
            let row = TurnFileRow()
            row.translatesAutoresizingMaskIntoConstraints = false
            let abs = f.path.hasPrefix("/") ? f.path : context.worktree + "/" + f.path
            if context.worktreeRemoved {
                // The file is gone from disk: open it from the kept history, or not at all.
                let prefix = context.worktree.hasSuffix("/") ? context.worktree : context.worktree + "/"
                let rel = abs.hasPrefix(prefix) ? String(abs.dropFirst(prefix.count)) : f.path
                row.onClick = context.onOpenHistoryFile.map { open in { open(rel) } }
            } else {
                row.onClick = { [weak self] in self?.ctx?.onOpenFile(abs, 1) }
            }
            row.toolTip = f.path
            let icon = NSImageView(image: FileIcons.icon(for: f.path))
            icon.translatesAutoresizingMaskIntoConstraints = false
            let name = oneLineLabel(size: 13, color: TX.secondary)
            name.stringValue = (f.path as NSString).lastPathComponent
            let count = oneLineLabel(size: 12, color: TX.added)
            if roast {
                name.font = UI.Font.monoUI(12); count.font = UI.Font.monoUI(11.5)
                count.textColor = ChromeTheme.current(for: self).enamel(.meadow)
            }
            count.stringValue = f.added > 0 ? "+\(f.added)" : "edited"
            if f.added == 0 { count.textColor = TX.dim }
            count.setContentHuggingPriority(.required, for: .horizontal)
            for v in [icon, name, count] as [NSView] { row.addSubview(v) }
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: row.leadingAnchor), icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 14), icon.heightAnchor.constraint(equalToConstant: 14),
                name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), name.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                count.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 8), count.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                count.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor),
                row.heightAnchor.constraint(equalToConstant: 20),
            ])
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        allChanges.isHidden = context.worktreeRemoved && context.onOpenHistoryFile == nil
        let needsMore = files.count > Self.collapsedCount
        more.isHidden = !needsMore
        moreHidden.isActive = !needsMore
        for c in moreShown { c.isActive = needsMore }
        more.attributedTitle = NSAttributedString(string: expanded ? "Show less ⌃" : "Show more ⌄", attributes: [.font: UI.Font.ui(UI.Font.body), .foregroundColor: TX.secondary])
        refresh()
    }

    @objc private func toggle() { expanded.toggle(); render() }
    @objc private func openReview() { ctx?.onReview() }
}

extension NSImage {
    /// A copy filled with `color` (for template symbols embedded in attributed strings).
    func tinted(_ color: NSColor) -> NSImage {
        let img = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        return img
    }
}
