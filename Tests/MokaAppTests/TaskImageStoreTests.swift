import XCTest
import AppKit
import MokaTasks

/// Task images live in the local store's JSON: they round-trip with their record, records saved before images decode
/// with none, the per-task budget is enforced, and nothing reaches the cache until the write succeeds.
@MainActor
final class TaskImageStoreTests: XCTestCase {
    private var directory: URL!
    private var fileURL: URL { directory.appendingPathComponent("local-tasks.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("moka-task-images-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRecordsSavedBeforeImagesDecodeWithNone() async throws {
        let store = LocalTaskStore(fileURL: fileURL)
        _ = try store.insert(TaskRecord(title: "Legacy"))
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [[String: Any]])
        records[0].removeValue(forKey: "images")
        try JSONSerialization.data(withJSONObject: records).write(to: fileURL)

        let tasks = try await LocalTaskStore(fileURL: fileURL).listTasks()
        XCTAssertEqual(tasks.map(\.title), ["Legacy"])
        XCTAssertEqual(tasks.first?.images, [])
    }

    func testImagesRoundTripWithTheTask() async throws {
        let first = TaskImage(filename: "shot.png", data: png(.systemRed))
        let second = TaskImage(filename: "second.png", data: png(.systemBlue))
        var record = TaskRecord(title: "With images")
        record.images = [first, second]

        let stored = try LocalTaskStore(fileURL: fileURL).insert(record)
        let reloaded = try await LocalTaskStore(fileURL: fileURL).listTasks()
        XCTAssertEqual(stored.images, [first, second])
        XCTAssertEqual(reloaded.map(\.images), [[first, second]], "ids, filenames and bytes survive the store")
    }

    func testRemovingAnImageAndDeletingTheTaskDropsTheBytes() async throws {
        let first = TaskImage(filename: "shot.png", data: png(.systemRed))
        let second = TaskImage(filename: "second.png", data: png(.systemBlue))
        var record = TaskRecord(title: "With images")
        record.images = [first, second]
        let store = LocalTaskStore(fileURL: fileURL)
        var stored = try store.insert(record)

        stored.images = [first]
        _ = try await store.update(stored)
        var reloaded = try await LocalTaskStore(fileURL: fileURL).listTasks()
        XCTAssertEqual(reloaded.first?.images, [first])
        XCTAssertFalse(try json().contains(second.data.base64EncodedString()), "the removed image is gone from the file")

        try await store.delete(stored)
        reloaded = try await LocalTaskStore(fileURL: fileURL).listTasks()
        XCTAssertTrue(reloaded.isEmpty)
        XCTAssertFalse(try json().contains(first.data.base64EncodedString()), "the task's images go with the record")
    }

    func testImagesOverTheBudgetAreRefused() async throws {
        let store = LocalTaskStore(fileURL: fileURL)
        let kept = try store.insert(TaskRecord(title: "Kept"))
        let huge = TaskImage(filename: "huge.png", data: Data(repeating: 0x41, count: TaskImage.budgetBytes + 1))
        var oversized = TaskRecord(title: "Too big")
        oversized.images = [huge]

        XCTAssertThrowsError(try store.insert(oversized))
        var edited = kept
        edited.images = [huge]
        await assertThrows("update over the budget") { _ = try await store.update(edited) }
        let cached = try await store.listTasks()
        let reloaded = try await LocalTaskStore(fileURL: fileURL).listTasks()
        XCTAssertEqual(cached.map(\.title), ["Kept"])
        XCTAssertEqual(reloaded.map(\.title), ["Kept"])
    }

    func testAFailedWriteLeavesTheCachedTaskUnchanged() async throws {
        let first = TaskImage(filename: "shot.png", data: png(.systemRed))
        let second = TaskImage(filename: "second.png", data: png(.systemBlue))
        var record = TaskRecord(title: "Cached")
        record.images = [first]
        let store = LocalTaskStore(fileURL: fileURL)
        let stored = try store.insert(record)
        _ = try await store.listTasks()   // the cache is warm

        // The store's directory becomes a file, so every write from here on fails.
        try FileManager.default.removeItem(at: directory)
        FileManager.default.createFile(atPath: directory.path, contents: Data("not a directory".utf8))
        var edited = stored
        edited.title = "Renamed"
        edited.images = [first, second]

        XCTAssertThrowsError(try store.insert(TaskRecord(title: "Another")))
        await assertThrows("update") { _ = try await store.update(edited) }
        await assertThrows("delete") { try await store.delete(stored) }

        let cached = try await store.listTasks()
        XCTAssertEqual(cached.map(\.title), ["Cached"])
        XCTAssertEqual(cached.first?.images, [first], "a failed write publishes nothing")
    }

    // MARK: Helpers

    private func json() throws -> String { try String(decoding: Data(contentsOf: fileURL), as: UTF8.self) }

    private func assertThrows(_ what: String, _ body: () async throws -> Void,
                              file: StaticString = #filePath, line: UInt = #line) async {
        do { try await body(); XCTFail("\(what) should have thrown", file: file, line: line) }
        catch { /* expected */ }
    }

    private func png(_ colour: NSColor) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        colour.setFill()
        NSRect(x: 0, y: 0, width: 8, height: 8).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }
}
