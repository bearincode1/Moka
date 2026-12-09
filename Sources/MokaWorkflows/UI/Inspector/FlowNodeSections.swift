import AppKit
import MokaCodeReview
import MokaCore

// MARK: - Command

/// The command line and its timeout (empty: the default).
@MainActor final class CommandSection: InspectorSection {
    static let defaultTimeout = 600

    private(set) var rows: [NSView] = []
    private var run: FieldCommit!
    private var timeout: FieldCommit!

    init(_ form: InspectorForm) {
        run = form.field("run", mono: true, placeholder: "make test") { value in form.command { $0.run = value } }
        timeout = form.field("timeout", placeholder: "\(Self.defaultTimeout)") { [weak self] value in
            let text = value.trimmingCharacters(in: .whitespaces)
            if text.isEmpty {
                form.command { $0.timeoutSec = Self.defaultTimeout }
            } else if let seconds = Int(text), seconds > 0 {
                form.command { $0.timeoutSec = seconds }
            } else {
                NSSound.beep()
                self?.timeout.revert()
            }
        }
        rows = [labeled("Command", run.field), labeled("Timeout (seconds)", timeout.field)]
    }

    func update(_ ctx: InspectorContext, force: Bool) {
        guard case .command(let c)? = ctx.node else { return }
        run.show(c.run, force: force)
        timeout.show(c.timeoutSec == Self.defaultTimeout ? "" : String(c.timeoutSec), force: force)
    }
}

// MARK: - Approval

/// The artifacts to approve (checklist of those earlier steps declare), the step that revises them, the message.
@MainActor final class ApprovalSection: InspectorSection {
    private(set) var rows: [NSView] = []
    private let form: InspectorForm
    private let checklist = NSStackView()
    /// The checklist's artifact names, in order.
    private var names: [String] = []
    private var reviseStep: FlatPopUpButton!
    private var message: FieldCommit!

    init(_ form: InspectorForm) {
        self.form = form
        checklist.orientation = .vertical
        checklist.alignment = .leading
        checklist.spacing = 2
        reviseStep = form.popup("reviseStep") { popup in
            let id = popup.selectedItem?.representedObject as? String ?? ""
            form.approval { $0.reviseStep = id }
        }
        message = form.field("message", placeholder: "What to look at") { value in
            form.approval { $0.message = value.isEmpty ? nil : value }
        }
        rows = [
            labeled("Artifacts to approve", checklist),
            labeled("Revise step", reviseStep, fill: false),
            labeled("Message", message.field),
        ]
    }

    func update(_ ctx: InspectorContext, force: Bool) {
        guard case .approval(let a)? = ctx.node else { return }
        let earlier = RecipeValidator.stepsBefore(a.id, in: ctx.recipe)
        let declared = earlier.flatMap { $0.artifacts.keys.sorted() }
        let next = declared + a.artifacts.filter { !declared.contains($0) }
        if next != names {
            names = next
            form.remove(prefix: "approve.")
            checklist.setViews(names.map { name in
                let title = declared.contains(name) ? name : "\(name) (not declared earlier)"
                return form.toggle("approve.\(name)", title: title) { [weak self] on in self?.check(name, on) }
            }, in: .top)
        }
        for name in names { (form.controls["approve.\(name)"] as? NSButton)?.state = a.artifacts.contains(name) ? .on : .off }

        // Steps that declare a checked artifact; a choice that no longer qualifies stays, marked.
        reviseStep.removeAllItems()
        reviseStep.addItem(withTitle: "None")
        reviseStep.lastItem?.representedObject = ""
        let candidates = earlier.filter { !Set($0.artifacts.keys).isDisjoint(with: a.artifacts) }.map(\.id)
        for id in candidates {
            reviseStep.addItem(withTitle: id)
            reviseStep.lastItem?.representedObject = id
        }
        if !a.reviseStep.isEmpty, !candidates.contains(a.reviseStep) {
            let isEarlier = earlier.contains { $0.id == a.reviseStep }
            reviseStep.addItem(withTitle: "\(a.reviseStep) (\(isEarlier ? "declares none" : "not an earlier step"))")
            reviseStep.lastItem?.representedObject = a.reviseStep
        }
        reviseStep.selectItem(at: reviseStep.itemArray.firstIndex { $0.representedObject as? String == a.reviseStep } ?? 0)
        message.show(a.message ?? "", force: force)
    }

    /// In checklist order.
    private func check(_ name: String, _ on: Bool) {
        form.approval { a in
            var set = Set(a.artifacts)
            if on { set.insert(name) } else { set.remove(name) }
            a.artifacts = self.names.filter(set.contains)
        }
    }
}

// MARK: - Repeat

/// Max iterations, the stop condition (kind + its fields; `of` lists the body's nodes) and what happens at the cap.
@MainActor final class RepeatSection: InspectorSection {
    private enum Kind: String, CaseIterable {
        case none = "None", verdict = "Verdict", contains = "Contains text", file = "File check"
    }
    private static let verdicts: [(Verdict, String)] = [
        (.approved, "Approved"), (.changesRequested, "Changes requested"), (.passed, "Passed"), (.failed, "Failed"),
    ]
    private static let caps: [(OnMaxIterations, String)] = [(.pause, "Pause"), (.abort, "Abort"), (.continueRun, "Continue")]
    static let lastNode = "Last node of the pass"

    private(set) var rows: [NSView] = []
    private let form: InspectorForm
    private var maxIterations: FieldCommit!
    private var stepper: NSStepper!
    private var kind: FlatPopUpButton!
    private var verdict: FlatPopUpButton!
    private var of: FlatPopUpButton!
    private var text: FieldCommit!
    private var path: FieldCommit!
    private var jsonPath: FieldCommit!
    private var value: FieldCommit!
    private var onCap: FlatPopUpButton!
    private var verdictRow: NSView!, ofRow: NSView!, textRow: NSView!, fileRows: NSView!

    init(_ form: InspectorForm) {
        self.form = form
        maxIterations = form.field("maxIterations") { [weak self] value in
            guard let n = Int(value.trimmingCharacters(in: .whitespaces)), (1...50).contains(n) else {
                NSSound.beep()
                self?.maxIterations.revert()
                return
            }
            form.loop { $0.maxIterations = n }
        }
        maxIterations.field.widthAnchor.constraint(equalToConstant: 48).isActive = true
        stepper = form.stepper("maxIterations.stepper", range: 1...50) { n in form.loop { $0.maxIterations = n } }
        kind = form.popup("stopKind") { [weak self] popup in
            guard let self, let kind = popup.titleOfSelectedItem.flatMap(Kind.init) else { return }
            form.loop { $0.stopCondition = self.condition(kind, from: $0.stopCondition) }
        }
        kind.addItems(withTitles: Kind.allCases.map(\.rawValue))
        verdict = form.popup("verdict") { popup in
            let wanted = Self.verdicts[max(0, popup.indexOfSelectedItem)].0
            form.loop { if case .verdict(_, let of)? = $0.stopCondition { $0.stopCondition = .verdict(wanted, of: of) } }
        }
        verdict.addItems(withTitles: Self.verdicts.map(\.1))
        of = form.popup("of") { popup in
            let id = popup.selectedItem?.representedObject as? String
            form.loop { l in
                switch l.stopCondition {
                case .verdict(let v, _)?: l.stopCondition = .verdict(v, of: id)
                case .containsText(let t, _)?: l.stopCondition = .containsText(t, of: id)
                default: break
                }
            }
        }
        text = form.field("containsText", placeholder: "Text in the output") { value in
            form.loop { l in
                if case .containsText(_, let of)? = l.stopCondition { l.stopCondition = .containsText(value, of: of) }
            }
        }
        /// Changes one part of a file check.
        func fileCheck(_ body: @escaping (inout String, inout String, inout JSONValue) -> Void) {
            form.loop { l in
                guard case .fileCheck(var p, var j, var v)? = l.stopCondition else { return }
                body(&p, &j, &v)
                l.stopCondition = .fileCheck(path: p, jsonPath: j, value: v)
            }
        }
        path = form.field("path", mono: true, placeholder: "status.json") { value in fileCheck { p, _, _ in p = value } }
        jsonPath = form.field("jsonPath", mono: true, placeholder: "$.complete") { value in fileCheck { _, j, _ in j = value } }
        self.value = form.field("value", mono: true, placeholder: "true") { value in
            fileCheck { _, _, v in v = Self.json(value) }
        }
        onCap = form.popup("onCap") { popup in
            let cap = Self.caps[max(0, popup.indexOfSelectedItem)].0
            form.loop { $0.onMaxIterations = cap }
        }
        onCap.addItems(withTitles: Self.caps.map(\.1))

        verdictRow = labeled("Verdict", verdict, fill: false)
        ofRow = labeled("Of", of, fill: false)
        textRow = labeled("Text", text.field)
        fileRows = inspectorColumn([labeled("File", path.field), labeled("JSON path", jsonPath.field),
                                    labeled("Value (JSON, or text)", self.value.field)])
        rows = [
            labeled("Max iterations", inspectorRow([maxIterations.field, stepper]), fill: false),
            labeled("Stop when", kind, fill: false),
            verdictRow, textRow, ofRow, fileRows,
            labeled("At the cap", onCap, fill: false),
        ]
    }

    func update(_ ctx: InspectorContext, force: Bool) {
        guard case .loop(let l)? = ctx.node else { return }
        maxIterations.show(String(l.maxIterations), force: force)
        stepper.integerValue = l.maxIterations
        let current: Kind
        var ofID: String?
        switch l.stopCondition {
        case nil: current = .none
        case .verdict(let v, let o)?:
            current = .verdict
            ofID = o
            verdict.selectItem(at: Self.verdicts.firstIndex { $0.0 == v } ?? 0)
        case .containsText(let t, let o)?:
            current = .contains
            ofID = o
            text.show(t, force: force)
        case .fileCheck(let p, let j, let v)?:
            current = .file
            path.show(p, force: force)
            jsonPath.show(j, force: force)
            value.show(Self.text(v), force: force)
        }
        kind.selectItem(withTitle: current.rawValue)
        verdictRow.isHidden = current != .verdict
        textRow.isHidden = current != .contains
        ofRow.isHidden = current != .verdict && current != .contains
        fileRows.isHidden = current != .file

        // The body's nodes, at any depth; a node named that is not in the body stays, marked.
        of.removeAllItems()
        of.addItem(withTitle: Self.lastNode)
        let body = l.steps.flatMap { $0.allNodes() }.map(\.id)
        for id in body {
            of.addItem(withTitle: id)
            of.lastItem?.representedObject = id
        }
        if let ofID, !body.contains(ofID) {
            of.addItem(withTitle: "\(ofID) (not in the body)")
            of.lastItem?.representedObject = ofID
        }
        of.selectItem(at: of.itemArray.firstIndex { $0.representedObject as? String == ofID } ?? 0)
        onCap.selectItem(at: Self.caps.firstIndex { $0.0 == l.onMaxIterations } ?? 0)
    }

    /// The condition of another kind, keeping its `of` node.
    private func condition(_ kind: Kind, from old: StopCondition?) -> StopCondition? {
        var of: String?
        switch old {
        case .verdict(_, let o)?, .containsText(_, let o)?: of = o
        default: break
        }
        switch kind {
        case .none: return nil
        case .verdict: if case .verdict? = old { return old }; return .verdict(.approved, of: of)
        case .contains: if case .containsText? = old { return old }; return .containsText("", of: of)
        case .file: if case .fileCheck? = old { return old }; return .fileCheck(path: "", jsonPath: "", value: .bool(true))
        }
    }

    /// The value as typed: JSON when it parses (`true`, `3`, `"x"`, `[1, 2]`), else the text itself.
    static func json(_ text: String) -> JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
    }

    /// A string shows bare unless that would read as another JSON value.
    static func text(_ value: JSONValue) -> String {
        if case .string(let s) = value, json(s) == value { return s }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

// MARK: - Parallel

@MainActor final class ParallelSection: InspectorSection {
    private static let policies: [JoinPolicy] = [.all, .allSettled, .any]
    private(set) var rows: [NSView] = []
    private var join: FlatPopUpButton!

    init(_ form: InspectorForm) {
        join = form.popup("joinPolicy") { popup in
            let policy = Self.policies[max(0, popup.indexOfSelectedItem)]
            form.parallel { $0.joinPolicy = policy }
        }
        join.addItems(withTitles: Self.policies.map(\.rawValue))
        rows = [labeled("Join policy", join, fill: false)]
    }

    func update(_ ctx: InspectorContext, force: Bool) {
        guard case .parallel(let p)? = ctx.node else { return }
        join.selectItem(at: Self.policies.firstIndex(of: p.joinPolicy) ?? 0)
    }
}
