import AppKit
import IDEmCodeReview
import IDEmCore

/// How a flow or stage state is shown: the Agents spinner while work is in progress, a themed SF Symbol otherwise.
struct FlowStatusCue: Equatable {
    /// The SF Symbol of the state; the one drawn when it does not spin.
    var symbol: String
    /// Work in progress: the spinner stands in for the symbol, unless the user asked for less motion.
    var spins: Bool
    var color: NSColor
    /// What assistive technologies read for the state.
    var label: String
}

/// The status cue shared by the flow list, the header, the stage rail and the spec messages.
@MainActor final class FlowStatusView: NSView {
    let spinner = NSProgressIndicator()
    let icon = NSImageView()
    private(set) var cue: FlowStatusCue?
    private var spinning = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        // The Agents panel's spinner: small and indeterminate, in a 14pt box.
        spinner.style = .spinning
        spinner.isIndeterminate = true
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        icon.symbolConfiguration = .init(pointSize: UI.Icon.small, weight: .regular)
        for view in [spinner, icon] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            let side: CGFloat = view === spinner ? 14 : UI.Icon.regular
            NSLayoutConstraint.activate([
                view.centerXAnchor.constraint(equalTo: centerXAnchor),
                view.centerYAnchor.constraint(equalTo: centerYAnchor),
                view.widthAnchor.constraint(equalToConstant: side),
                view.heightAnchor.constraint(equalToConstant: side),
            ])
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: UI.Icon.regular), heightAnchor.constraint(equalToConstant: UI.Icon.regular),
        ])
        setAccessibilityElement(true)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ cue: FlowStatusCue, reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        self.cue = cue
        let animate = cue.spins && !reduceMotion
        spinner.isHidden = !animate
        icon.isHidden = animate
        if spinning != animate {
            spinning = animate
            if animate { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        }
        icon.image = NSImage(systemSymbolName: cue.symbol, accessibilityDescription: cue.label)
        icon.contentTintColor = cue.color
        setAccessibilityLabel(cue.label)
        toolTip = cue.label
    }
}

/// A status cue and its message, like the transcript's "● text" lines.
@MainActor func statusRow(_ text: String, _ cue: FlowStatusCue, textColor: NSColor = RV.text) -> NSView {
    let status = FlowStatusView()
    status.show(cue)
    let row = NSStackView(views: [status, WrapLabel(text, font: RV.sans(UI.Font.base), color: textColor)])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 8
    row.translatesAutoresizingMaskIntoConstraints = false
    return row
}
