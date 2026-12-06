import AppKit
import IDEmCodeReview
import IDEmCore

/// The recipe itself: its name (renaming its file), description and inputs (name, kind, required, default).
@MainActor final class RecipeSection: InspectorSection {
    private static let kinds: [WorkflowInput.Kind] = [.prompt, .string, .file]

    private(set) var rows: [NSView] = []
    private let form: InspectorForm
    private var name: FieldCommit!
    private var summary: FieldCommit!
    private let inputRows = NSStackView()
    /// The inputs' names, in row order.
    private var names: [String] = []

    /// `rename`: the new name → why it was refused, nil when the recipe is being renamed.
    init(_ form: InspectorForm, rename: @escaping (String) -> String?) {
        self.form = form
        let nameError = form.errorLabel("name")
        name = form.field("name", mono: true) { [weak self] value in
            let refusal = rename(value)
            form.setError("name", refusal)
            if refusal != nil { self?.name.keepsTypedText = true }
        }
        name.onRevert = { form.setError("name", nil) }
        summary = form.field("description", placeholder: "What the recipe does") { value in
            form.changeRecipe { $0.description = value.isEmpty ? nil : value }
        }
        inputRows.orientation = .vertical
        inputRows.alignment = .leading
        inputRows.spacing = 4
        let inputError = form.errorLabel("inputs")
        let add = form.button("+ Input", title: "+ Input") { [weak self] in self?.addInput() }
        rows = [
            labeled("Name", inspectorColumn([name.field, nameError], spacing: 4)),
            labeled("Description", summary.field),
            labeled("Inputs", inspectorColumn([inputRows, inputError, add], spacing: 4)),
        ]
    }

    func update(_ ctx: InspectorContext, force: Bool) {
        name.show(ctx.recipe.name, force: force)
        summary.show(ctx.recipe.description ?? "", force: force)
        let inputs = ctx.recipe.inputs
        names = inputs.keys.sorted()
        // Rows come and go with the count and are otherwise refreshed in place (a field being typed in stays).
        while inputRows.arrangedSubviews.count > names.count {
            let i = inputRows.arrangedSubviews.count - 1
            inputRows.arrangedSubviews[i].removeFromSuperview()
            form.remove(prefix: "input.\(i).")
        }
        while inputRows.arrangedSubviews.count < names.count { addRow(inputRows.arrangedSubviews.count) }
        for (i, key) in names.enumerated() {
            guard let input = inputs[key] else { continue }
            form.fields["input.\(i).name"]?.show(key, force: force)
            form.fields["input.\(i).default"]?.show(input.defaultValue ?? "", force: force)
            (form.controls["input.\(i).kind"] as? NSPopUpButton)?.selectItem(at: Self.kinds.firstIndex(of: input.kind) ?? 0)
            (form.controls["input.\(i).required"] as? NSButton)?.state = input.required ? .on : .off
        }
    }

    private func addRow(_ i: Int) {
        let name = form.field("input.\(i).name", mono: true, placeholder: "name") { [weak self] value in
            self?.renameInput(at: i, to: value)
        }
        name.onRevert = { [weak form] in form?.setError("inputs", nil) }
        let kind = form.popup("input.\(i).kind") { [weak self] popup in
            let kind = Self.kinds[max(0, popup.indexOfSelectedItem)]
            self?.changeInput(at: i) { $0.kind = kind }
        }
        kind.addItems(withTitles: Self.kinds.map(\.rawValue))
        kind.size = .small
        let required = form.toggle("input.\(i).required", title: "required") { [weak self] on in
            self?.changeInput(at: i) { $0.required = on }
        }
        let value = form.field("input.\(i).default", placeholder: "default") { [weak self] value in
            self?.changeInput(at: i) { $0.defaultValue = value.isEmpty ? nil : value }
        }
        let remove = form.button("input.\(i).remove", title: "−") { [weak self] in
            guard let self, self.names.indices.contains(i) else { return }
            let key = self.names[i]
            self.form.setError("inputs", nil)
            self.form.changeRecipe { $0.inputs[key] = nil }
        }
        name.field.widthAnchor.constraint(equalToConstant: 72).isActive = true
        let row = inspectorRow([name.field, kind, required, value.field, remove], flexible: [value.field])
        inputRows.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: inputRows.widthAnchor).isActive = true
        form.applyEditable()
    }

    private func changeInput(at i: Int, _ body: @escaping (inout WorkflowInput) -> Void) {
        guard names.indices.contains(i) else { return }
        let key = names[i]
        form.changeRecipe { r in
            guard var input = r.inputs[key] else { return }
            body(&input)
            r.inputs[key] = input
        }
    }

    private func renameInput(at i: Int, to value: String) {
        guard names.indices.contains(i), let field = form.fields["input.\(i).name"] else { return }
        let old = names[i]
        let new = value.trimmingCharacters(in: .whitespaces)
        let refusal: String?
        if new.isEmpty || new.contains(where: { $0.isWhitespace || "{}.".contains($0) }) {
            refusal = "Input name \"\(new)\" is invalid; it cannot be empty or hold spaces, dots or braces."
        } else if new != old, names.contains(new) {
            refusal = "Input \"\(new)\" already exists."
        } else {
            refusal = nil
        }
        form.setError("inputs", refusal)
        guard refusal == nil else { field.keepsTypedText = true; return }
        form.changeRecipe { r in r.inputs[new] = r.inputs.removeValue(forKey: old) }
    }

    /// `input-N`, a string input nobody requires.
    private func addInput() {
        var n = 1
        while names.contains("input-\(n)") { n += 1 }
        let key = "input-\(n)"
        form.changeRecipe { $0.inputs[key] = WorkflowInput(kind: .string) }
    }
}
