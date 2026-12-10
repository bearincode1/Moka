import XCTest
import AppKit
import SwiftUI
@testable import MokaCore
@testable import MokaApp

/// Every Settings page is built from the form kit: boxed text fields and pop-ups, no system grouped form controls.
@MainActor final class SettingsKitTests: XCTestCase {
    private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var found: [T] = []
        func walk(_ v: NSView) { if let t = v as? T { found.append(t) }; v.subviews.forEach(walk) }
        walk(view)
        return found
    }

    /// Hosts one Settings page, tall enough that nothing is left unbuilt below the fold.
    private func page(_ d: SettingsDestination, _ body: (NSView) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("settings-kit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        RoastTestTheme.with(dark: true, roast: true) {
            var settings = AppSettings()
            let registry = ThemeRegistry()
            let appearance = AppearanceModel(store: ThemeStore(directory: dir, registry: registry), registry: registry,
                                             readSettings: { settings }, writeSettings: { $0(&settings) }, reapply: {})
            appearance.refresh()
            let host = NSHostingView(rootView: SettingsView(model: SettingsModel(), appearance: appearance, destination: d))
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 3200), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = host
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            body(host)
            win.contentView = nil
            win.close()
        }
    }

    func testNoPageUsesSystemPopUpsOrTextFields() {
        for d in SettingsDestination.allCases {
            page(d) { host in
                let systemPopUps = all(NSPopUpButton.self, in: host).filter { !($0 is FieldPopUpButton) }
                XCTAssertEqual(systemPopUps.count, 0, "\(d): pop-ups are the kit's")
                let boxed = Set(all(FieldTextBox.self, in: host).map { ObjectIdentifier($0.field) })
                let loose = all(NSTextField.self, in: host).filter { $0.isEditable && !boxed.contains(ObjectIdentifier($0)) }
                XCTAssertEqual(loose.count, 0, "\(d): editable text sits in the kit's box")
            }
        }
    }

    func testPagesHoldTheirKitControls() {
        page(.editor) { host in
            XCTAssertEqual(all(FieldTextBox.self, in: host).count, 2, "shell, excluded folders")
            XCTAssertGreaterThanOrEqual(all(FieldPopUpButton.self, in: host).count, 2, "interface and editor fonts")
        }
        page(.servers) { host in
            XCTAssertEqual(all(FieldPopUpButton.self, in: host).count, 2, "PHP and Python servers")
            XCTAssertEqual(all(FieldTextBox.self, in: host).count, 1, "licence key")
        }
        page(.agents) { host in
            XCTAssertEqual(all(FieldPopUpButton.self, in: host).count, 2, "default agent, finish action")
            XCTAssertGreaterThanOrEqual(all(FieldTextBox.self, in: host).count, 2, "a name and a command per profile")
        }
        page(.review) { host in
            XCTAssertGreaterThanOrEqual(all(FieldPopUpButton.self, in: host).count, 1, "review agent")
            XCTAssertEqual(all(FieldTextBox.self, in: host).count, 2, "default model, GitLab host")
        }
        page(.tasks) { host in
            XCTAssertEqual(all(FieldTextBox.self, in: host).count, 8, "site, project, email, token and four status mappings")
            XCTAssertEqual(all(FieldPopUpButton.self, in: host).count, 1, "Scrum board")
        }
        page(.appearance) { host in
            XCTAssertEqual(all(FieldPopUpButton.self, in: host).count, 4, "appearance, light theme, dark theme, material")
            XCTAssertEqual(all(QuietSegmentedControl.self, in: host).count, 1, "Islands")
        }
    }

    func testStepperBoxStepsWithinItsRange() {
        XCTAssertEqual(FieldStepper.stepped(8, by: -1, in: 8...32), 8)
        XCTAssertEqual(FieldStepper.stepped(8, by: 1, in: 8...32), 9)
        XCTAssertEqual(FieldStepper.stepped(32, by: 1, in: 8...32), 32)
    }
}
