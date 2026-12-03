import XCTest
import IDEmCore
@testable import IDEmLSP

final class SwiftRootTests: XCTestCase {
    func testPackageRootDetection() throws {
        let fm = FileManager.default
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("idem-swroot-\(UUID().uuidString)")
        defer { try? fm.removeItem(atPath: base) }
        try fm.createDirectory(atPath: base + "/mono/Tools/Pkg/Sources", withIntermediateDirectories: true)
        try "// pkg".write(toFile: base + "/mono/Tools/Pkg/Package.swift", atomically: true, encoding: .utf8)
        try fm.createDirectory(atPath: base + "/plain/Sources", withIntermediateDirectories: true)
        try "// pkg".write(toFile: base + "/Package.swift", atomically: true, encoding: .utf8)
        try "// pkg".write(toFile: base + "/direct.swift", atomically: true, encoding: .utf8)
        // root itself
        XCTAssertEqual(LanguageServerManager.swiftPackageRoot(for: base), base)
        // nested two levels down
        XCTAssertEqual(LanguageServerManager.swiftPackageRoot(for: base + "/mono"), base + "/mono/Tools/Pkg")
        // ancestor
        XCTAssertEqual(LanguageServerManager.swiftPackageRoot(for: base + "/plain"), base)
        try fm.removeItem(atPath: base + "/Package.swift")
        XCTAssertEqual(LanguageServerManager.swiftPackageRoot(for: base + "/plain"), base + "/plain")
    }

    @MainActor func testManagerRespectsPluginSwitch() async {
        var s = AppSettings()
        s.swiftServer = LanguageServerCommand(executable: "definitely-not-sourcekit-xyz", arguments: [])
        let m = LanguageServerManager(rootPath: "/tmp", settings: s)
        let c = await m.client(for: .swift)
        XCTAssertNil(c)
        guard case .notInstalled = m.status(for: .swift) else { return XCTFail("\(m.status(for: .swift))") }
        s.enabledPlugins.remove(.swiftIntelligence)
        let off = LanguageServerManager(rootPath: "/tmp", settings: s)
        let c2 = await off.client(for: .swift)
        XCTAssertNil(c2)
        XCTAssertEqual(off.status(for: .swift), .stopped)
    }
}

final class LiveSourceKitTests: XCTestCase {
    func testLive() async throws {
        guard let exe = Shell.resolveServer("sourcekit-lsp") else { throw XCTSkip("sourcekit-lsp not available") }
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("idem-sk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir + "/Sources/Demo", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let manifest = """
        // swift-tools-version:5.9
        import PackageDescription
        let package = Package(name: "Demo", targets: [.target(name: "Demo")])
        """
        try manifest.write(toFile: dir + "/Package.swift", atomically: true, encoding: .utf8)
        let file = dir + "/Sources/Demo/Greeter.swift"
        let src = "struct Greeter {\n    func hello() -> String { \"hi\" }\n}\nlet g = Greeter()\nlet s = g.hello()\nlet t = g.he\n"
        try src.write(toFile: file, atomically: true, encoding: .utf8)
        let c = LSPClient(command: LanguageServerCommand(executable: exe, arguments: []), rootPath: dir, languages: [.swift])
        do { try await c.start() } catch { throw XCTSkip("sourcekit-lsp failed to start: \(error)") }
        await c.didOpen(path: file, language: .swift, text: src)
        // Index warm-up: retry for a while.
        var items: [CompletionItem] = []
        var defs: [SourceLocation] = []
        let end = Date().addingTimeInterval(40)
        while Date() < end {
            items = (try? await c.completion(path: file, position: .init(line: 5, character: 12))) ?? []
            defs = (try? await c.definition(path: file, position: .init(line: 4, character: 12))) ?? []
            if items.contains(where: { $0.label.hasPrefix("hello") }) && !defs.isEmpty { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let hover = try? await c.hover(path: file, position: .init(line: 4, character: 12))
        await c.shutdown()
        XCTAssertTrue(items.contains { $0.label.hasPrefix("hello") }, "\(items.map(\.label).prefix(10))")
        XCTAssertFalse(defs.isEmpty, "no definition")
        XCTAssertEqual(defs.first.map { ($0.path as NSString).lastPathComponent }, "Greeter.swift")
        XCTAssertNotNil(hover ?? nil)
    }
}
