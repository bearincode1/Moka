import AppKit
import IDEmCore

/// The Changes tab: the request's files and its findings. Opening either happens in the editor, not here.
@MainActor final class ReviewChangesListView: NSView {
    var onOpenFile: ((_ relativePath: String, _ line: Int) -> Void)?

    private let filesTable = ReviewTextTable(columns: [("File", 190), ("+/-", 70), ("AI", 44)], rowHeight: 24)
    private let findingsTable = ReviewTextTable(columns: [("Severity", 76), ("Finding", 230), ("Where", 150),
                                                           ("Status", 96)], rowHeight: 30)
    private let note = NSTextField(wrappingLabelWithString: "")
    private var files: [ReviewDiffFile] = []
    private var findings: [ReviewFinding] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.isHidden = true

        filesTable.onSelect = { [weak self] row in
            guard let self, let row, row < self.files.count else { return }
            let file = self.files[row]
            self.onOpenFile?(file.path, ReviewPositions.firstChange(in: file))
        }
        findingsTable.onSelect = { [weak self] row in
            guard let self, let row, row < self.findings.count else { return }
            let finding = self.findings[row]
            guard finding.anchored else { return }
            self.onOpenFile?(finding.file, finding.line)
        }

        let stack = NSStackView(views: [sectionLabel("Files"), filesTable,
                                        sectionLabel("Findings"), findingsTable, note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for v in [filesTable, findingsTable, note] as [NSView] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            filesTable.heightAnchor.constraint(greaterThanOrEqualToConstant: 90),
            findingsTable.heightAnchor.constraint(greaterThanOrEqualToConstant: 110),
        ])
        filesTable.setContentHuggingPriority(.init(1), for: .vertical)
    }

    private func sectionLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text.uppercased())
        l.font = .systemFont(ofSize: 10, weight: .semibold)
        l.textColor = .secondaryLabelColor
        return l
    }

    func update(diff: ReviewDiff?, findings: [ReviewFinding], message: String?) {
        self.files = diff?.files ?? []
        self.findings = findings
        filesTable.rows = files.map { file in
            let count = findings.filter { $0.anchored && $0.file == file.path }.count
            let counts = NSMutableAttributedString(string: "+\(file.additions) ", attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.systemGreen])
            counts.append(NSAttributedString(string: "−\(file.deletions)", attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.systemRed]))
            let badge = NSAttributedString(string: count == 0 ? "–" : "\(count)", attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: count == 0 ? .regular : .bold),
                .foregroundColor: count == 0 ? NSColor.tertiaryLabelColor : NSColor.systemOrange])
            return [NSAttributedString(string: file.path, attributes: [
                        .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]),
                    counts, badge]
        }
        findingsTable.rows = findings.map { finding in
            [NSAttributedString(string: finding.severity.displayName, attributes: [
                 .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                 .foregroundColor: FindingCardView.color(for: finding.severity)]),
             NSAttributedString(string: finding.heading, attributes: [
                 .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]),
             NSAttributedString(string: finding.anchored ? finding.locationLabel : finding.locationLabel + " (unanchored)",
                                attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                                             .foregroundColor: finding.anchored ? NSColor.secondaryLabelColor : NSColor.systemOrange]),
             NSAttributedString(string: finding.status.displayName, attributes: [
                 .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])]
        }
        note.stringValue = message ?? ""
        note.isHidden = (message ?? "").isEmpty
    }

    var fileCount: Int { files.count }
    var findingCount: Int { findings.count }
}
