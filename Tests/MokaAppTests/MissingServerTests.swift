import XCTest
import AppKit
@testable import MokaApp
import MokaCore
import MokaLSP

/// A file whose language server is not installed says so above the text, and offers to install it.
@MainActor
final class MissingServerTests: XCTestCase {
    /// A window with `Card.tsx` open and its server at a path of its own, where nothing is yet.
    private func window(on: Bool = true, _ body: (ProjectWindowController, _ server: String) async throws -> Void) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-server-\(UUID())")
        let root = temp.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try "let a = 1\n".write(to: root.appendingPathComponent("Card.tsx"), atomically: true, encoding: .utf8)
        try "body {}\n".write(to: root.appendingPathComponent("a.css"), atomically: true, encoding: .utf8)
        let server = temp.appendingPathComponent("typescript-language-server").path
        let environment = AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data")))
        environment.update {
            $0.jsServer = LanguageServerCommand(executable: server, arguments: [])
            if on { $0.enabledPlugins.insert(.jsIntelligence) }
        }
        let wasDismissed = MissingServer.isDismissed("jsIntelligence")
        MissingServer.setDismissed("jsIntelligence", false)
        let c = ProjectWindowController(project: ProjectRecord(name: "Server", rootPath: root.path), environment: environment)
        defer { c.close(); MissingServer.setDismissed(server, false); MissingServer.setDismissed("jsIntelligence", wasDismissed) }
        await c.bootstrapTask?.value
        c.openFile(canonicalPath(root.path) + "/Card.tsx")
        try await body(c, server)
    }
    private func wait(_ what: String, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(8)
        while !done(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), what)
    }

    func testSaysWhatIsMissingUntilDismissed() async throws {
        try await window { c, server in
            let bar = c.editorArea(forPane: 0).serverBar
            try await wait("the bar shows") { !bar.isHidden }
            XCTAssertEqual(bar.message, "TypeScript needs typescript-language-server for suggestions and errors.")
            XCTAssertTrue(bar.offersInstall)
            c.openFile(c.current.path + "/a.css")
            XCTAssertTrue(bar.isHidden, "nothing is missing for CSS")
            c.openFile(c.current.path + "/Card.tsx")
            XCTAssertFalse(bar.isHidden)
            bar.onDismiss?()
            XCTAssertTrue(bar.isHidden)
            XCTAssertTrue(MissingServer.isDismissed(server))
            c.refreshEditorArea()
            XCTAssertTrue(bar.isHidden, "it does not come back")
        }
    }

    func testConnectsTheOpenFilesOnceInstalled() async throws {
        try await window { c, server in
            let bar = c.editorArea(forPane: 0).serverBar
            try await wait("the bar shows") { !bar.isHidden }
            c.waitForServer(of: .typescript, every: 0.05)
            XCTAssertEqual(bar.message, "Installing typescript-language-server in the terminal…")
            XCTAssertFalse(bar.offersInstall)
            try """
            #!/usr/bin/env python3
            import sys, json
            while True:
                n = 0
                while True:
                    l = sys.stdin.buffer.readline()
                    if not l: sys.exit()
                    if not l.strip(): break
                    k, _, v = l.partition(b":")
                    if k.lower() == b"content-length": n = int(v)
                m = json.loads(sys.stdin.buffer.read(n))
                if "id" in m and "method" in m:
                    b = json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": {"capabilities": {}}}).encode()
                    sys.stdout.buffer.write(b"Content-Length: %d\\r\\n\\r\\n" % len(b) + b); sys.stdout.buffer.flush()
            """.write(toFile: server, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server)
            try await wait("the open file is connected") { c.current.documents[0].lspOpened }
            XCTAssertEqual(c.current.lsp.status(for: .typescript), .running)
            try await wait("the bar goes") { bar.isHidden }
            c.environment.update { $0.enabledPlugins.remove(.jsIntelligence) }
            try await wait("a file whose server went is no longer connected") { !c.current.documents[0].lspOpened }
            c.environment.update { $0.enabledPlugins.insert(.jsIntelligence) }
            try await wait("and is again when it comes back") { c.current.documents[0].lspOpened }
        }
    }

    /// Off until the user wants it, as it takes memory: a file it is for is where they find out.
    func testOffersToTurnOnWhatIsOff() async throws {
        try await window(on: false) { c, _ in
            let bar = c.editorArea(forPane: 0).serverBar
            XCTAssertFalse(bar.isHidden)
            XCTAssertEqual(bar.message, "TypeScript suggestions and errors are turned off.")
            XCTAssertFalse(bar.offersInstall)
            XCTAssertTrue(bar.offersTurnOn)
            bar.onTurnOn?()
            try await wait("next it is missing") { bar.offersInstall }
            XCTAssertFalse(bar.offersTurnOn)
            c.environment.update { $0.enabledPlugins.remove(.jsIntelligence) }
            try await wait("off again") { bar.offersTurnOn }
            bar.onDismiss?()
            XCTAssertTrue(bar.isHidden)
        }
    }

    func testOnlyOffersCommandsItKnows() {
        XCTAssertEqual(LSPClient.installCommand(for: "/opt/x/intelephense"), "npm i -g intelephense")
        XCTAssertEqual(LSPClient.installCommand(for: "sourcekit-lsp"), "xcode-select --install")
        XCTAssertNil(LSPClient.installCommand(for: "my-own-server"))
        let bar = MissingServerBar()
        bar.show(language: "PHP", server: "/opt/x/my-own-server", canInstall: false, installing: false)
        XCTAssertFalse(bar.offersInstall)
        XCTAssertEqual(bar.message, "PHP needs my-own-server for suggestions and errors.")
    }

    func testSnapshots() async throws {
        guard ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil else { return }
        try await window { c, _ in
            c.window?.setContentSize(NSSize(width: 1100, height: 420))
            try await wait("the bar shows") { !c.editorArea(forPane: 0).serverBar.isHidden }
            for dark in [false, true] {
                RoastTestTheme.with(dark: dark, roast: true) { ViewSnapshot.writeWindow(c.window!, dark: dark, name: "server-missing-\(dark ? "dark" : "light")") }
            }
        }
        try await window(on: false) { c, _ in
            c.window?.setContentSize(NSSize(width: 1100, height: 420))
            RoastTestTheme.with(dark: true, roast: true) { ViewSnapshot.writeWindow(c.window!, dark: true, name: "server-off-dark") }
        }
    }
}
