import XCTest
import AppKit
@testable import IDEmApp
import IDEmCore
import IDEmAgents

@MainActor
final class AgentIntegrationTests: XCTestCase {
    func testPluginDisabledHidesAgents() {
        var app = AppSettings()
        var project = ProjectSettings()
        XCTAssertTrue(ProjectWindowController.agentsEnabled(settings: app, projectSettings: project))

        project.disabledPlugins = [.agents]
        XCTAssertFalse(ProjectWindowController.agentsEnabled(settings: app, projectSettings: project))
        project.disabledPlugins = []
        app.enabledPlugins.remove(.agents)
        XCTAssertFalse(ProjectWindowController.agentsEnabled(settings: app, projectSettings: project))

        let stripe = ToolStripe(top: [.agents, .project], bottom: [], edge: .minX)
        XCTAssertFalse(stripe.isToolHidden(.agents))
        stripe.setHidden(.agents, true)
        XCTAssertTrue(stripe.isToolHidden(.agents))
        XCTAssertFalse(stripe.isToolHidden(.project))
        XCTAssertEqual(StatusBar.Tool.agents.anchor, .right)
        XCTAssertEqual(StatusBar.Tool.agents.shortcutHint, "⌘9")
    }

    func testDockBadgeReflectsNeedsUser() {
        let center = AgentCenter.shared
        let a = UUID(), b = UUID()
        center.report(project: a, needsUser: 2)
        center.report(project: b, needsUser: 1)
        XCTAssertEqual(NSApplication.shared.dockTile.badgeLabel, "3")
        center.report(project: a, needsUser: 0)
        XCTAssertEqual(NSApplication.shared.dockTile.badgeLabel, "1")
        center.forget(project: b)
        XCTAssertEqual(NSApplication.shared.dockTile.badgeLabel ?? "", "")
        XCTAssertEqual(AgentCenter.badgeLabel(total: 0), "")
    }

    func testNotificationPolicy() {
        XCTAssertTrue(AgentCenter.shouldNotify(.needsApproval, appActive: false, showingSession: true, enabled: true))
        XCTAssertTrue(AgentCenter.shouldNotify(.failed, appActive: true, showingSession: false, enabled: true))
        XCTAssertFalse(AgentCenter.shouldNotify(.doneUnreviewed, appActive: true, showingSession: true, enabled: true))
        XCTAssertFalse(AgentCenter.shouldNotify(.working, appActive: false, showingSession: false, enabled: true))
        XCTAssertFalse(AgentCenter.shouldNotify(.needsInput, appActive: false, showingSession: false, enabled: false))
    }

    func testOldSettingsJSONDecodesAgentProfilesToNil() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"fontSize": 14}"#.utf8))
        XCTAssertNil(s.agentProfiles)
        XCTAssertEqual(s.effectiveAgentProfiles, AgentProfile.builtIns)
        var edited = s
        edited.agentProfiles = [AgentProfile(id: "x", name: "X", icon: "star", command: "x", args: ["--acp"], env: ["A": "1"])]
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(edited))
        XCTAssertEqual(back.agentProfiles, edited.agentProfiles)
    }

    func testOldSettingsGetAgentsPluginOnceThenRespectDisable() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"enabledPlugins":["symbolIndex"]}"#.utf8))
        XCTAssertTrue(old.isEnabled(.agents))
        var off = old
        off.enabledPlugins.remove(.agents)
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(off))
        XCTAssertFalse(back.isEnabled(.agents))
    }

    func testCanonicalPathMatching() {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("idem-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/a.php"
        FileManager.default.createFile(atPath: file, contents: Data())
        let real = (file as NSString).resolvingSymlinksInPath          // /var/... vs /private/var/...
        let viaPrivate = file.hasPrefix("/private") ? String(file.dropFirst(8)) : "/private" + file
        XCTAssertTrue(ProjectWindowController.samePath(file, viaPrivate))
        XCTAssertTrue(ProjectWindowController.samePath(dir + "/../" + (dir as NSString).lastPathComponent + "/a.php", real))
        XCTAssertFalse(ProjectWindowController.samePath(file, dir + "/b.php"))
    }

    func testApprovalOptionPicking() {
        let opts = [PermissionOption(id: "r", name: "No", kind: "reject_once"), PermissionOption(id: "a", name: "Yes", kind: "allow_once")]
        let many = [PermissionOption(id: "always", name: "Always", kind: "allow_always"), PermissionOption(id: "once", name: "Once", kind: "allow_once"),
                    PermissionOption(id: "ra", name: "Never", kind: "reject_always"), PermissionOption(id: "ro", name: "No", kind: "reject_once")]
        XCTAssertEqual(AgentCenter.option(in: many, allow: true), "once", "Allow prefers allow_once")
        XCTAssertEqual(AgentCenter.option(in: many, allow: false), "ro")
        XCTAssertEqual(AgentCenter.option(in: [many[0]], allow: true), "always", "falls back to the first allow_*")
        XCTAssertEqual(AgentCenter.option(in: opts, allow: true), "a")
        XCTAssertEqual(AgentCenter.option(in: opts, allow: false), "r")
    }

    func testFreshProjectDefaultsToProjectTool() {
        XCTAssertEqual(ProjectWindowController.initialLeftTool(saved: nil, agentsAvailable: true), .project)
        XCTAssertEqual(ProjectWindowController.initialLeftTool(saved: "garbage", agentsAvailable: true), .project)
        XCTAssertEqual(ProjectWindowController.initialLeftTool(saved: "Agents", agentsAvailable: true), .project, "Agents moved to the right dock")
        XCTAssertEqual(ProjectWindowController.initialLeftTool(saved: "Agents", agentsAvailable: false), .project)
        XCTAssertNil(ProjectWindowController.initialLeftTool(saved: "", agentsAvailable: true))
    }
}

@MainActor
final class FinalReviewAppTests: XCTestCase {
    func testNotificationBodyCarriesToolTitle() {
        let cmd = "rm -rf ~/projects/important"
        XCTAssertTrue(AgentCenter.notificationBody(status: .needsApproval, permissionTitle: cmd).contains(cmd))
        let none = AgentCenter.notificationBody(status: .needsApproval, permissionTitle: nil)
        XCTAssertFalse(none.isEmpty)
        XCTAssertNotEqual(none, "Waiting for your approval")
        XCTAssertEqual(AgentCenter.notificationBody(status: .failed, permissionTitle: cmd), "Failed")
    }

    func testProfileArgsAndEnvAllowSpacesAndCommas() {
        let args = ["--flag", "a value with spaces", "x,y"]
        XCTAssertEqual(ProfileText.parseArgs(ProfileText.formatArgs(args)), args)
        let env = ["PATH_X": "/a b/c,d", "K": "v=1"]
        XCTAssertEqual(ProfileText.parseEnv(ProfileText.formatEnv(env)), env)
        XCTAssertEqual(ProfileText.parseEnv("bad line\n=novalue\nOK=1"), ["OK": "1"])
    }

    func testCheckProfileDoesNotRunInHome() async throws {
        let out = NSTemporaryDirectory() + "cwd-\(UUID().uuidString).txt"
        defer { try? FileManager.default.removeItem(atPath: out) }
        let p = AgentProfile(id: "t", name: "T", icon: "x", command: "/bin/sh", args: ["-c", "pwd > \"$OUT\"; exit 1"], env: ["OUT": out])
        _ = await SettingsModel.checkProfile(p)
        let cwd = (try? String(contentsOfFile: out, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        XCTAssertFalse(cwd.isEmpty)
        XCTAssertNotEqual(cwd, NSHomeDirectory())
        XCTAssertTrue(cwd.contains("idem-agent-check"), cwd)
    }
}
