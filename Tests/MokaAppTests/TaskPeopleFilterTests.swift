import XCTest
import AppKit
import MokaCore
import MokaTasks
@testable import MokaApp

/// The board's people filter: who is listed, in what order, and which tasks a selection keeps.
@MainActor
final class TaskPeopleFilterTests: XCTestCase {
    private func task(_ key: String, _ name: String?, id: String? = nil) -> TaskRecord {
        var task = TaskRecord(key: key, title: key, source: .jira)
        task.assignee = name
        task.assigneeID = id
        return task
    }

    private var tasks: [TaskRecord] {
        [task("FN-1", "Zoe Park", id: "acc-zoe"), task("FN-2", "Ana Ruiz", id: "acc-ana"),
         task("FN-3", "Zoe Park", id: "acc-zoe"), task("FN-4", nil), task("FN-5", "Ben Lee", id: "acc-ben")]
    }

    func testPeopleAreListedMeFirstThenByNameThenUnassigned() {
        let people = TaskPerson.people(in: tasks, me: "acc-zoe")
        XCTAssertEqual(people.map(\.name), ["Zoe Park", "Ana Ruiz", "Ben Lee", "Unassigned"])
        XCTAssertEqual(people.map(\.count), [2, 1, 1, 1])
        XCTAssertEqual(TaskPerson.people(in: tasks, me: nil).map(\.name), ["Ana Ruiz", "Ben Lee", "Zoe Park", "Unassigned"])
    }

    func testNoUnassignedFaceWhenEveryoneHasAnOwner() {
        XCTAssertFalse(TaskPerson.people(in: Array(tasks.prefix(3)), me: nil).contains(where: \.isUnassigned))
    }

    func testFilterKeepsTheSelectedPeoplesTasks() {
        XCTAssertEqual(TaskPerson.filter(tasks, by: []).count, 5)
        XCTAssertEqual(TaskPerson.filter(tasks, by: ["acc-zoe"]).map(\.key), ["FN-1", "FN-3"])
        XCTAssertEqual(TaskPerson.filter(tasks, by: ["acc-ana", TaskPerson.unassignedID]).map(\.key), ["FN-2", "FN-4"])
    }

    func testLocalTasksAreFiledByName() {
        var local = TaskRecord(title: "Copy")
        local.assignee = "  Ana  "
        XCTAssertEqual(local.assigneeKey, "Ana")
        local.assignee = " "
        XCTAssertNil(local.assigneeKey)
    }

    func testAvatarColourIsStableForAName() {
        XCTAssertEqual(PersonAvatar.stripe(for: "Ana Ruiz"), PersonAvatar.stripe(for: "Ana Ruiz"))
        XCTAssertEqual(TaskWorkspaceInitials.of("Dani Sanchez"), "DS")
    }

    func testStaleSelectionIsDroppedWhenThePersonLeaves() {
        let board = TaskManagerPanel(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        board.configure(tasks: tasks, source: .jira, jiraEnabled: true)
        board.selectedPeople = ["acc-ben", "acc-zoe"]
        board.configure(tasks: Array(tasks.prefix(4)), source: .jira, jiraEnabled: true)
        XCTAssertEqual(board.selectedPeople, ["acc-zoe"])
        board.configure(tasks: [], source: .local, jiraEnabled: true)
        XCTAssertEqual(board.selectedPeople, [])
    }

    func testSnapshotWithPeopleFilter() {
        var shown = tasks
        for index in shown.indices { shown[index].status = TaskStatus.allCases[index % 4] }
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let board = TaskManagerPanel(frame: NSRect(x: 0, y: 0, width: 1100, height: 560))
                board.configure(tasks: shown, source: .jira, jiraEnabled: true)
                board.configurePeople(currentUserKey: "acc-zoe", avatars: [:])
                board.selectedPeople = ["acc-zoe"]
                let window = NSWindow(contentRect: board.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = board
                board.layoutSubtreeIfNeeded()
                ViewSnapshot.write(board, size: board.bounds.size, dark: dark, name: "task-board-people-\(dark ? "dark" : "light")")
                window.contentView = nil
                window.close()
            }
        }
    }
}
