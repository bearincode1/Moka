import XCTest
import AppKit
import SwiftUI
import IDEmCore
import IDEmTasks
@testable import IDEmApp

/// The task board's look: enamel lanes, counts in the header, initials for assignees.
@MainActor
final class TaskBoardRoastTests: XCTestCase {
    func testLanesHaveTheirOwnEnamels() {
        XCTAssertEqual(TaskStatus.allCases.map(TaskBoardLook.stripe), [.lagoon, .tangerine, .plum, .meadow])
        XCTAssertEqual([TaskPriority.low, .medium, .high].map(TaskBoardLook.stripe), [.lagoon, .marigold, .poppy])
    }

    func testRoastHeadingsUseTheHeadingFace() {
        RoastTestTheme.with(dark: false, roast: true) { XCTAssertTrue(TaskBoardLook(dark: false).roast) }
        RoastTestTheme.with(dark: false, roast: false) { XCTAssertFalse(TaskBoardLook(dark: false).roast) }
    }

    func testSnapshots() {
        var tasks = [
            TaskRecord(key: "T-12", title: "Fix the cart total", description: "The cart total ignores discounts on bundles.", status: .todo),
            TaskRecord(key: "T-13", title: "Dark mode for the settings window", status: .inProgress),
            TaskRecord(key: "T-14", title: "Export CSV", description: "Add an export action to the results grid.", status: .review),
            TaskRecord(key: "T-9", title: "Onboarding copy", status: .done),
        ]
        tasks[0].priority = .high
        tasks[1].priority = .medium
        tasks[1].assignee = "Dani Sanchez"
        tasks[2].priority = .low
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let board = TaskManagerPanel(frame: NSRect(x: 0, y: 0, width: 1100, height: 560))
                board.configure(tasks: tasks, source: .local, jiraEnabled: false)
                let window = NSWindow(contentRect: board.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = board
                board.layoutSubtreeIfNeeded()
                ViewSnapshot.write(board, size: board.bounds.size, dark: dark, name: "task-board-\(dark ? "dark" : "light")-roast")
                // Leave nothing running: a live SwiftUI board keeps the main run loop busy for the tests that follow.
                window.contentView = nil
                window.close()
            }
        }
    }
}
