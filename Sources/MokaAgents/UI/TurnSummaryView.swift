import AppKit
import UniformTypeIdentifiers
import MokaCore

struct TurnFile: Equatable {
    var path: String
    var added: Int
    var removed: Int = 0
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

/// The files the agent edited during a turn, between hairlines: each name with its `+n` in meadow and `−n` in poppy,
/// collapsed after four, and a full-width "Review changes ›" that opens the review.
@MainActor final class TurnSummaryView: NSView {
    static let collapsedCount = 4
    static let rowHeight: CGFloat = 30
    private let allChanges = FolioButton(.secondary, title: "Review changes", chevron: true)
    private let list = NSStackView()
    private let more = NSButton(title: "", target: nil, action: nil)
    private let topRule = HairlineView()
    private let bottomRule = HairlineView()
    private var expanded = false
    private var files: [TurnFile] = []
    private var ctx: TranscriptContext?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        allChanges.target = self; allChanges.action = #selector(openReview)
        allChanges.stretches = true
        allChanges.toolTip = "Review all the session's changes"
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 0
        more.isBordered = false
        more.target = self; more.action = #selector(toggle)
        let stack = NSStackView(views: [topRule, list, more, allChanges, bottomRule])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 0
        stack.setCustomSpacing(6, after: topRule)
        stack.setCustomSpacing(8, after: list)
        stack.setCustomSpacing(8, after: more)
        stack.setCustomSpacing(14, after: allChanges)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for v in [topRule, list, allChanges, bottomRule] as [NSView] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    var rowCount: Int { list.arrangedSubviews.count }
    var titleText: String { let n = files.count; return "\(n) file\(n == 1 ? "" : "s") changed" }
    var showMoreTitle: String? { more.isHidden ? nil : more.title }
    var reviewButtonForTesting: FolioButton { allChanges }
    func toggleForTesting() { toggle() }

    func configure(files: [TurnFile], context: TranscriptContext) {
        self.files = files; ctx = context
        render()
    }

    private func render() {
        guard let context = ctx else { return }
        let c = context.style.chrome
        setAccessibilityLabel(titleText)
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
            let name = oneLineLabel(size: 14, weight: .medium, color: c.text)
            name.stringValue = (f.path as NSString).lastPathComponent
            let count = NSTextField(labelWithAttributedString: Self.counts(f, chrome: c))
            count.translatesAutoresizingMaskIntoConstraints = false
            count.setContentHuggingPriority(.required, for: .horizontal)
            count.setContentCompressionResistancePriority(.required, for: .horizontal)
            for v in [name, count] as [NSView] { row.addSubview(v) }
            NSLayoutConstraint.activate([
                name.leadingAnchor.constraint(equalTo: row.leadingAnchor), name.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                count.trailingAnchor.constraint(equalTo: row.trailingAnchor), count.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                name.trailingAnchor.constraint(lessThanOrEqualTo: count.leadingAnchor, constant: -8),
                row.heightAnchor.constraint(equalToConstant: Self.rowHeight),
            ])
            row.setAccessibilityElement(true)
            row.setAccessibilityRole(.button)
            row.setAccessibilityLabel("\(name.stringValue), \(count.stringValue)")
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        allChanges.isHidden = context.worktreeRemoved && context.onOpenHistoryFile == nil
        more.isHidden = files.count <= Self.collapsedCount
        more.attributedTitle = NSAttributedString(string: expanded ? "Show less" : "Show \(files.count - Self.collapsedCount) more",
                                                  attributes: [.font: UI.Font.ui(12.5), .foregroundColor: c.secondaryText])
    }

    /// `+8 −4`: added in meadow, removed in poppy; a file with neither counted says "edited".
    static func counts(_ f: TurnFile, chrome c: ChromeTheme) -> NSAttributedString {
        let font = UI.Font.ui(14, .semibold)
        let s = NSMutableAttributedString()
        if f.added > 0 { s.append(NSAttributedString(string: "+\(f.added)", attributes: [.font: font, .foregroundColor: c.meadow])) }
        if f.removed > 0 {
            if s.length > 0 { s.append(NSAttributedString(string: " ", attributes: [.font: font])) }
            s.append(NSAttributedString(string: "−\(f.removed)", attributes: [.font: font, .foregroundColor: c.poppy]))
        }
        if s.length == 0 { s.append(NSAttributedString(string: "edited", attributes: [.font: UI.Font.ui(13), .foregroundColor: c.mutedText])) }
        return s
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
