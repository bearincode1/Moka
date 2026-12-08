import XCTest
import AppKit
import MokaCore
@testable import MokaWorkflows

/// Renders the recipe map for reviewing the look (`MOKA_SNAPSHOT_DIR`). Asserts only that the views build.
@MainActor
final class RecipeMapSnapshots: XCTestCase {
    static let variants: [(tag: String, dark: Bool, roast: Bool)] = [("dark-roast", true, true), ("light-roast", false, true), ("moka-dark", true, false)]

    private func settle(_ view: NSView?) {
        for _ in 0..<4 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); view?.layoutSubtreeIfNeeded() }
    }

    private func shoot(_ view: NSView, _ size: NSSize, dark: Bool, _ name: String) {
        let host = ThemedView(frame: NSRect(origin: .zero, size: size))
        host.fill = { $0.panel }
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = host
        settle(host)
        ViewSnapshot.write(host, size: size, dark: dark, name: name)
        w.contentView = nil
        w.close()
    }

    /// A run of feature-pipeline part-way through its second code pass.
    static func statesRun() throws -> WorkflowRun {
        let r = try builtInRecipe("feature-pipeline")
        return mapRun(r, [
            ("requirements", "requirements", .done, nil),
            ("design-loop", "design-loop", .done, nil),
            ("design-loop[1]/design-draft", "design-draft", .done, nil),
            ("design-loop[1]/design-review", "design-review", .done, .approved),
            ("approve-spec", "approve-spec", .done, nil),
            ("plan", "plan", .done, nil),
            ("code-loop", "code-loop", .running, nil),
            ("code-loop[1]/implement", "implement", .done, nil),
            ("code-loop[2]/implement", "implement", .done, nil),
            ("code-loop[2]/run-tests", "run-tests", .running, nil),
        ])
    }

    func testMapAlone() throws {
        let r = try builtInRecipe("feature-pipeline")
        for v in Self.variants {
            try RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                let structure = RecipeMapView(frame: .zero)
                structure.update(recipe: r)
                structure.selectedNodeID = "design-review"
                shoot(structure, NSSize(width: 900, height: 300), dark: v.dark, "map-structure-\(v.tag)")
                XCTAssertEqual(structure.nodeIDs.count, r.allNodes.count)

                let states = RecipeMapView(frame: .zero)
                states.update(recipe: r, run: try Self.statesRun())
                shoot(states, NSSize(width: 900, height: 300), dark: v.dark, "map-states-\(v.tag)")

                let other = recipe(step("fix"), mapGate("approve-spec"), .review(ReviewNode(id: "review", role: "reviewer")),
                                   step("archive"), mapLoop("retry", step("verify", role: "validator")))
                let more = RecipeMapView(frame: .zero)
                more.update(recipe: other, run: mapRun(other, [("fix", "fix", .failed, nil), ("approve-spec", "approve-spec", .needsUser, nil),
                                                              ("review", "review", .done, .changesRequested), ("archive", "archive", .skipped, nil),
                                                              ("retry", "retry", .needsUser, nil), ("retry[3]/verify", "verify", .done, .failed)]))
                shoot(more, NSSize(width: 900, height: 140), dark: v.dark, "map-other-states-\(v.tag)")

                let narrow = RecipeMapView(frame: .zero)
                narrow.update(recipe: r)
                shoot(narrow, NSSize(width: 360, height: 560), dark: v.dark, "map-narrow-\(v.tag)")
            }
        }
    }
}
