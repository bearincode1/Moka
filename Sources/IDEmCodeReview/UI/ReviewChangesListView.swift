import AppKit
import IDEmCore

/// The Changes tab: the request's files and its findings. Opening either happens in the editor, not here.
@MainActor final class ReviewChangesListView: NSView {
    var onOpenFile: ((_ relativePath: String, _ line: Int) -> Void)?

    private let filesList = ReviewRowsList()
    private let findingsList = ReviewRowsList()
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
        filesList.onSelect = { [weak self] row in self?.openFile(row) }
        findingsList.onSelect = { [weak self] row in self?.openFinding(row) }

        let stack = NSStackView(views: [sectionLabel("Files"), filesList,
                                        sectionLabel("Findings"), findingsList, note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for v in [filesList, findingsList, note] as [NSView] {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            filesList.heightAnchor.constraint(greaterThanOrEqualToConstant: 90),
            findingsList.heightAnchor.constraint(greaterThanOrEqualToConstant: 110),
        ])
        filesList.setContentHuggingPriority(.init(1), for: .vertical)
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
        filesList.setRows(files.map { file in
            FileRowView(file: file, findings: findings.filter { $0.anchored && $0.file == file.path }.count)
        })
        findingsList.setRows(findings.map { FindingRowView(finding: $0) })
        note.stringValue = message ?? ""
        note.isHidden = (message ?? "").isEmpty
    }

    /// Opens the file at `index` in the editor, at its first changed line.
    func openFile(_ index: Int?) {
        guard let index, index < files.count else { return }
        onOpenFile?(files[index].path, ReviewPositions.firstChange(in: files[index]))
    }

    /// Opens the finding at `index` in the editor, at its line.
    func openFinding(_ index: Int?) {
        guard let index, index < findings.count, findings[index].anchored else { return }
        onOpenFile?(findings[index].file, findings[index].line)
    }

    var fileCount: Int { files.count }
    var findingCount: Int { findings.count }
}
