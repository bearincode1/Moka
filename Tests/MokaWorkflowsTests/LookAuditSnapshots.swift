import XCTest
import AppKit
import MokaCore
@testable import MokaWorkflows

/// Renders the Workflows sheets that have no snapshot of their own, for reviewing the look. Asserts nothing about pixels.
@MainActor
final class LookAuditSnapshots: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil,
                          "writes pictures for review and checks nothing: set MOKA_SNAPSHOT_DIR to run it")
    }

    static let variants: [(tag: String, dark: Bool, roast: Bool)] = [("dark-roast", true, true), ("light-roast", false, true), ("moka-dark", true, false)]

    private func settle(_ view: NSView?) {
        for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); view?.layoutSubtreeIfNeeded() }
    }

    private func shoot(_ view: NSView, _ size: NSSize, dark: Bool, _ name: String) {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = view
        settle(view)
        ViewSnapshot.write(view, size: size, dark: dark, name: name)
        w.contentView = nil
        w.close()
    }

    /// Presents a sheet on a scratch window and snapshots its content view.
    private func shootSheet(dark: Bool, _ name: String, present: (NSWindow) -> Void) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        present(w)
        settle(w.attachedSheet?.contentView)
        if let sheet = w.attachedSheet, let content = sheet.contentView {
            sheet.appearance = w.appearance
            settle(content)
            ViewSnapshot.write(content, size: content.frame.size, dark: dark, name: name)
            w.endSheet(sheet)
        } else { XCTFail("no sheet for \(name)") }
        w.close()
    }

    private static let profiles = [
        AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "claude"),
        AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "codex"),
    ]

    func testLaunchSheet() throws {
        let entries = try BuiltInResources.recipes().map { item -> RecipeEntry in
            let r = try builtInRecipe(item.name)
            return RecipeEntry(name: item.name, scope: .builtIn, url: nil, text: item.text, recipe: r, error: nil)
        }
        let entry = try XCTUnwrap(entries.first { $0.name == "bugfix" })
        let r = try XCTUnwrap(entry.recipe)
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                let sheet = LaunchSheet(entry: entry, recipes: entries, planner: { inputs, choices in
                    LaunchPlanner.plan(recipe: r, inputs: inputs, role: builtInRole, projectSettings: choices, defaultProfile: "claude",
                                       profileExists: { ["claude", "codex"].contains($0) },
                                       profileName: { id in Self.profiles.first { $0.id == id }?.name ?? id })
                }, role: builtInRole, profiles: Self.profiles, advertisedModels: { _ in ["opus", "sonnet"] }, isDirty: { true },
                   baseCommit: "abc1234def567")
                shootSheet(dark: v.dark, "audit-wf-launch-\(v.tag)") { sheet.present(in: $0) }
            }
        }
    }

    func testRolesSheetAndChooser() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("wf-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("project/.moka/workflows/roles"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("user"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let library = WorkflowLibrary(projectRoot: base.appendingPathComponent("project").path, userDirectory: base.appendingPathComponent("user"))
        defer { library.stopWatching() }
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                let sheet = RolesSheet(library: library, profiles: Self.profiles, advertisedModels: { _ in ["opus"] }, roleSetting: { _ in nil })
                shoot(sheet.view, NSSize(width: 760, height: 540), dark: v.dark, "audit-wf-roles-\(v.tag)")
            }
        }
    }

    func testQuestionsPane() async throws {
        let (runner, host, _, _, _, _) = makeRunner()
        let id = try await runner.launch(request(recipe(.step(StepNode(
            id: "propose", role: "spec-writer", prompt: "Propose", artifacts: ["change": "{{run.dir}}/change.md"],
            requireQuestions: true)))))
        await MokaWorkflowsTests.settle()
        host.complete(host.starts[0].id, """
            ## Questions
            1. Swap the hardcoded `-light.svg` images on load, so dark-mode visitors see no light flash?
               Why: decides whether site/index.html lines 93-223 are part of this change.
               - Yes, include it in this change (recommended) — a small script before first paint fixes the flash
               - No, keep it for a separate change — smaller diff now; the flash stays
            2. Consolidate the duplicated dark palette into one definition?
               Why: touches the CSS structure; more diff now, less drift later.
               - Yes, one source of truth (recommended) — one :root block for dark
               - Leave it as is — no risk to the light theme
            3. For a first-time visitor, follow the OS setting or default to dark? — Guess: follow the OS
            """)
        await MokaWorkflowsTests.settle()
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                let pane = QuestionsDetailView(runner: runner, runID: id, key: "propose", title: "propose",
                                               execution: runner.run(id)!.executions["propose"]!)
                let host = WFCard(fill: { $0.panel }, radius: 0)
                pin(pane, to: host)
                shoot(host, NSSize(width: 900, height: 640), dark: v.dark, "questions-q1-\(v.tag)")
                pane.setAnswer(1, "Only if the light theme output stays the same")
                pane.tapNext()
                shoot(host, NSSize(width: 900, height: 640), dark: v.dark, "questions-q2-\(v.tag)")
                pane.tapNext(); pane.setAskBack(2, "What does the picker do on mobile?")
                shoot(host, NSSize(width: 900, height: 640), dark: v.dark, "questions-q3-\(v.tag)")
                pane.tapNext()
                shoot(host, NSSize(width: 900, height: 640), dark: v.dark, "questions-review-\(v.tag)")
            }
        }
    }
}
