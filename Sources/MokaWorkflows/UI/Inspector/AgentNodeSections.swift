import AppKit
import MokaCodeReview
import MokaCore

/// The role picker's last item: opens the roles sheet.
let editRolesTitle = "Edit roles…"
private let editRolesTag = 1

/// Fills a role picker: every role with its access and, when it can be told, the agent it runs in this project
/// ("coder · write → Claude Code · opus"); a role no file declares is listed as unknown. "Edit roles…" comes last.
@MainActor func fillRolePopup(_ popup: NSPopUpButton, selected: String, _ ctx: InspectorContext) {
    popup.removeAllItems()
    for role in ctx.roles.sorted(by: { $0.id < $1.id }) {
        var title = "\(role.id) · \(role.access == .write ? "write" : "read-only")"
        if let agent = ctx.agents.roleAgent(role.id) {
            let name = ctx.profiles.first { $0.id == agent.profileID }?.name ?? agent.profileID
            title += " → \(name)" + ((agent.model ?? "").isEmpty ? "" : " · \(agent.model ?? "")")
        }
        popup.addItem(withTitle: title)
        popup.lastItem?.representedObject = role.id
    }
    if !ctx.roles.contains(where: { $0.id == selected }) {
        popup.addItem(withTitle: "\(selected) (unknown)")
        popup.lastItem?.representedObject = selected
    }
    popup.menu?.addItem(.separator())
    popup.addItem(withTitle: editRolesTitle)
    popup.lastItem?.tag = editRolesTag
    selectRole(selected, in: popup)
}

@MainActor private func selectRole(_ id: String?, in popup: NSPopUpButton) {
    popup.selectItem(at: popup.itemArray.firstIndex { $0.representedObject as? String == id } ?? -1)
}

/// The role picker's action: a role is handed to `set`; "Edit roles…" opens the roles sheet and puts the node's role
/// (`current`) back in the picker, the node unchanged.
@MainActor func rolePicked(_ form: InspectorForm, current: @escaping () -> String?,
                           set: @escaping (String) -> Void) -> (FlatPopUpButton) -> Void {
    { popup in
        if popup.selectedItem?.tag == editRolesTag {
            selectRole(current(), in: popup)
            form.onEditRoles()
            return
        }
        guard let id = popup.selectedItem?.representedObject as? String else { return }
        set(id)
    }
}

// MARK: - Step

/// role, profile/model override, prompt with Insert reference, artifacts, continue session, capture output.
@MainActor final class StepSection: InspectorSection {
    static let roleDefault = "Role default"

    private(set) var rows: [NSView] = []
    private let form: InspectorForm
    private var role: FlatPopUpButton!
    private var profile: FlatPopUpButton!
    private var model: FieldCommit!
    private var prompt: PromptEditor!
    private var references: FlatPopUpButton!
    private let artifactRows = NSStackView()
    private var artifactKeys: [String] = []
    private var continueSession: WorkflowSwitch!
    private var captureOutput: WorkflowSwitch!
    private var command: FieldCommit!
    private var commandTimeout: FieldCommit!

    init(_ form: InspectorForm) {
        self.form = form
        role = form.popup("role", action: rolePicked(form, current: {
            if case .step(let s)? = form.node { return s.role }
            return nil
        }, set: { id in form.step { $0.role = id } }))
        // Another profile: its own models, so the model goes.
        profile = form.popup("profile") { popup in
            let id = popup.selectedItem?.representedObject as? String
            form.step { s in
                guard s.profile != id else { return }
                s.profile = id
                s.model = nil
            }
        }
        model = form.combo("model", placeholder: "Profile default") { value in
            let model = value.trimmingCharacters(in: .whitespaces)
            form.step { $0.model = model.isEmpty ? nil : model }
        }
        prompt = form.promptEditor("prompt") { text in form.step { $0.prompt = text } }
        references = form.popup("references", pullsDown: true) { [weak self] popup in
            guard let self, popup.indexOfSelectedItem > 0, let token = popup.titleOfSelectedItem else { return }
            popup.selectItem(at: 0)
            self.prompt.insert(token)
        }
        references.size = .small
        let add = form.button("+ Artifact", title: "+ Artifact") { [weak self] in self?.addArtifact() }
        let artifactError = form.errorLabel("artifacts")
        artifactRows.orientation = .vertical
        artifactRows.alignment = .leading
        artifactRows.spacing = 4
        artifactRows.translatesAutoresizingMaskIntoConstraints = false
        continueSession = form.toggle("continueSession", title: "Reuse this step's session on later passes") { on in
            form.step { $0.continueSession = on }
        }
        captureOutput = form.toggle("captureOutput", title: "Capture output") { on in form.step { $0.captureOutput = on } }
        // Run a command instead: when it renders to text, Moka runs it and starts no agent.
        command = form.field("command", mono: true, placeholder: "Empty: the agent runs this step") { value in
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            form.step { $0.command = text.isEmpty ? nil : value }
        }
        commandTimeout = form.field("commandTimeout", placeholder: "\(StepNode.defaultCommandTimeout)") { [weak self] value in
            let text = value.trimmingCharacters(in: .whitespaces)
            if text.isEmpty {
                form.step { $0.commandTimeoutSec = nil }
            } else if let seconds = Int(text), seconds > 0 {
                form.step { $0.commandTimeoutSec = seconds }
            } else {
                NSSound.beep()
                self?.commandTimeout.revert()
            }
        }

        let spacer = NSView()
        let promptHeader = inspectorRow([inspectorCaption("Prompt"), spacer, references], flexible: [spacer])
        rows = [
            labeled("Role", role, fill: false),
            labeled("Agent", inspectorRow([profile, model.field], flexible: [model.field])),
            inspectorColumn([promptHeader, prompt.view], spacing: 4),
            labeled("Artifacts", inspectorColumn([artifactRows, artifactError, add], spacing: 4)),
            inspectorColumn([continueSession, captureOutput], spacing: 2),
            labeled("Run a command instead", inspectorColumn([command.field, labeled("Timeout (seconds)", commandTimeout.field)],
                                                             spacing: 4)),
        ]
    }

    func update(_ ctx: InspectorContext, force: Bool) {
        guard case .step(let s)? = ctx.node else { return }
        fillRolePopup(role, selected: s.role, ctx)

        profile.removeAllItems()
        profile.addItem(withTitle: Self.roleDefault)
        for p in ctx.profiles {
            profile.addItem(withTitle: p.name)
            profile.lastItem?.representedObject = p.id
        }
        if let id = s.profile, !ctx.profiles.contains(where: { $0.id == id }) {
            profile.addItem(withTitle: "\(id) (not installed)")
            profile.lastItem?.representedObject = id
        }
        profile.selectItem(at: profile.itemArray.firstIndex { $0.representedObject as? String == s.profile } ?? 0)
        let combo = model.field as! NSComboBox
        let models = s.profile.map(ctx.agents.advertisedModels) ?? []
        if combo.objectValues.compactMap({ $0 as? String }) != models {
            combo.removeAllItems()
            combo.addItems(withObjectValues: models)
            combo.numberOfVisibleItems = max(1, min(10, models.count))
        }
        model.show(s.model ?? "", force: force)
        form.setAvailable("model", s.profile != nil)

        prompt.show(s.prompt, force: force)
        references.removeAllItems()
        references.addItem(withTitle: "Insert reference")
        for ref in ctx.references { references.addItem(withTitle: TemplateRenderer.template(ref)) }
        form.setAvailable("references", !ctx.references.isEmpty)

        showArtifacts(s.artifacts, force: force)
        continueSession.state = s.continueSession ? .on : .off
        captureOutput.state = s.captureOutput ? .on : .off
        command.show(s.command ?? "", force: force)
        commandTimeout.show(s.commandTimeoutSec.map(String.init) ?? "", force: force)
    }

    // MARK: Artifacts

    /// One row per artifact, by name: rows are added or removed as the count changes and otherwise refreshed in place,
    /// so a field being typed in stays where it is.
    private func showArtifacts(_ artifacts: [String: String], force: Bool) {
        artifactKeys = artifacts.keys.sorted()
        while artifactRows.arrangedSubviews.count > artifactKeys.count {
            let i = artifactRows.arrangedSubviews.count - 1
            artifactRows.arrangedSubviews[i].removeFromSuperview()
            form.remove(prefix: "artifact.\(i).")
        }
        while artifactRows.arrangedSubviews.count < artifactKeys.count { addRow(artifactRows.arrangedSubviews.count) }
        for (i, key) in artifactKeys.enumerated() {
            form.fields["artifact.\(i).name"]?.show(key, force: force)
            form.fields["artifact.\(i).path"]?.show(artifacts[key] ?? "", force: force)
        }
    }

    private func addRow(_ i: Int) {
        let name = form.field("artifact.\(i).name", mono: true, placeholder: "name") { [weak self] value in
            self?.renameArtifact(at: i, to: value)
        }
        name.onRevert = { [weak form] in form?.setError("artifacts", nil) }
        let path = form.field("artifact.\(i).path", mono: true, placeholder: "{{run.dir}}/file.md") { [weak self] value in
            guard let self, self.artifactKeys.indices.contains(i) else { return }
            let key = self.artifactKeys[i]
            self.form.step { $0.artifacts[key] = value }
        }
        let remove = form.button("artifact.\(i).remove", title: "−") { [weak self] in
            guard let self, self.artifactKeys.indices.contains(i) else { return }
            let key = self.artifactKeys[i]
            self.form.setError("artifacts", nil)
            self.form.step { $0.artifacts[key] = nil }
        }
        name.field.widthAnchor.constraint(equalToConstant: 80).isActive = true
        let row = inspectorRow([name.field, path.field, remove], flexible: [path.field])
        artifactRows.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: artifactRows.widthAnchor).isActive = true
        form.applyEditable()
    }

    private func renameArtifact(at i: Int, to value: String) {
        guard artifactKeys.indices.contains(i), let field = form.fields["artifact.\(i).name"] else { return }
        let old = artifactKeys[i]
        let new = value.trimmingCharacters(in: .whitespaces)
        let refusal: String?
        if new.isEmpty {
            refusal = "An artifact needs a name."
        } else if new != old, artifactKeys.contains(new) {
            refusal = "Artifact \"\(new)\" already exists."
        } else {
            refusal = nil
        }
        form.setError("artifacts", refusal)
        guard refusal == nil else { field.keepsTypedText = true; return }
        form.step { s in
            let path = s.artifacts.removeValue(forKey: old)
            s.artifacts[new] = path ?? ""
        }
    }

    /// `artifact-N`, the first name no node of the recipe declares, written under the run's folder.
    private func addArtifact() {
        var taken: Set<String> = []
        for case .step(let s) in form.recipe.allNodes { taken.formUnion(s.artifacts.keys) }
        var n = 1
        while taken.contains("artifact-\(n)") { n += 1 }
        let name = "artifact-\(n)"
        form.step { $0.artifacts[name] = "{{run.dir}}/\(name).md" }
    }
}

// MARK: - Review

/// role and the severities that block.
@MainActor final class ReviewSection: InspectorSection {
    static let severities = ["critical", "high", "medium", "low", "info"]

    private(set) var rows: [NSView] = []
    private let form: InspectorForm
    private var role: FlatPopUpButton!
    private var toggles: [String: WorkflowSwitch] = [:]
    private var level: FlatPopUpButton!
    private let checklist = NSStackView()
    /// The checklist's node ids, in order.
    private var checkIDs: [String] = []

    init(_ form: InspectorForm) {
        self.form = form
        role = form.popup("role", action: rolePicked(form, current: {
            if case .review(let r)? = form.node { return r.role }
            return nil
        }, set: { id in form.review { $0.role = id } }))
        for severity in Self.severities {
            toggles[severity] = form.toggle("blocking.\(severity)", title: severity) { on in
                form.review { r in
                    var set = Set(r.blocking)
                    if on { set.insert(severity) } else { set.remove(severity) }
                    // In severity order; values Moka does not know stay at the end.
                    r.blocking = Self.severities.filter(set.contains) + r.blocking.filter { !Self.severities.contains($0) }
                }
            }
        }
        level = form.popup("level") { popup in
            let raw = popup.selectedItem?.representedObject as? String
            form.review { $0.level = raw.flatMap(ReviewLevel.init(rawValue:)) }
        }
        level.addItem(withTitle: "Project's level")
        for l in ReviewLevel.allCases {
            level.addItem(withTitle: l.title)
            level.lastItem?.representedObject = l.rawValue
        }
        checklist.orientation = .vertical
        checklist.alignment = .leading
        checklist.spacing = 2
        rows = [
            labeled("Role", role, fill: false),
            labeled("Blocking severities", inspectorColumn(Self.severities.compactMap { toggles[$0] }, spacing: 2)),
            labeled("Pickiness", level, fill: false),
            labeled("Checks (results the reviewer sees)", checklist),
        ]
    }

    func update(_ ctx: InspectorContext, force: Bool) {
        guard case .review(let r)? = ctx.node else { return }
        fillRolePopup(role, selected: r.role, ctx)
        for (severity, toggle) in toggles { toggle.state = r.blocking.contains(severity) ? .on : .off }
        level.selectItem(at: level.itemArray.firstIndex { $0.representedObject as? String == r.level?.rawValue } ?? 0)

        // Earlier nodes with a result; a check that no longer qualifies stays, marked.
        let candidates = RecipeValidator.checkCandidates(for: r.id, in: ctx.recipe)
        let next = candidates + r.checks.filter { !candidates.contains($0) }
        if next != checkIDs {
            checkIDs = next
            form.remove(prefix: "check.")
            checklist.setViews(checkIDs.map { id in
                let title = candidates.contains(id) ? id : "\(id) (does not run before this review)"
                return form.toggle("check.\(id)", title: title) { [form] on in
                    form.review { r in
                        let set = Set(r.checks).union(on ? [id] : []).subtracting(on ? [] : [id])
                        r.checks = next.filter(set.contains)
                    }
                }
            }, in: .top)
        }
        for id in checkIDs { (form.controls["check.\(id)"] as? NSButton)?.state = r.checks.contains(id) ? .on : .off }
    }
}
