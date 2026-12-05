import AppKit
import IDEmCore

/// Laravel `artisan make:*` / Symfony MakerBundle `bin/console make:*` generators.
enum Generators {
    struct Command: Equatable { var name: String; var description: String }

    /// Parses `php artisan list --format=json` / `php bin/console list --format=json` and keeps `make:*`.
    static func makeCommands(fromListJSON json: String) -> [Command] {
        guard let start = json.firstIndex(of: "{"),
              let obj = try? JSONSerialization.jsonObject(with: Data(json[start...].utf8)) as? [String: Any],
              let cmds = obj["commands"] as? [[String: Any]] else { return [] }
        return cmds.compactMap { c in
            guard let name = c["name"] as? String, name.hasPrefix("make:") else { return nil }
            return Command(name: name, description: (c["description"] as? String) ?? "")
        }.sorted { $0.name < $1.name }
    }

    /// Extracts created file paths from generator output, e.g.
    /// `INFO  Controller [app/Http/Controllers/UserController.php] created successfully.` (Laravel)
    /// ` created: src/Controller/UserController.php` (Symfony MakerBundle).
    static func createdFiles(fromOutput out: String, root: String) -> [String] {
        var files: [String] = []
        let patterns = [#"\[([^\]]+\.(?:php|blade\.php|js|ts|vue|json|yaml|yml|xml|twig))\]"#, #"created:\s+(\S+)"#]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            for m in re.matches(in: out, range: NSRange(location: 0, length: (out as NSString).length)) {
                var path = (out as NSString).substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
                if !path.hasPrefix("/") { path = root + "/" + path }
                if !files.contains(path) { files.append(path) }
            }
        }
        return files
    }
}

extension ProjectWindowController {
    @objc func newFrameworkClass(_ sender: Any?) {
        let root = current.path
        let fm = FileManager.default
        let console: [String]
        if fm.fileExists(atPath: root + "/artisan") { console = ["artisan"] }
        else if fm.fileExists(atPath: root + "/bin/console") { console = ["bin/console"] }
        else {
            let a = NSAlert(); a.messageText = "No Laravel or Symfony console found"
            a.informativeText = "Generators use `php artisan make:*` (Laravel) or `php bin/console make:*` (Symfony MakerBundle)."
            a.runModal(); return
        }
        statusBar.progress.stringValue = "Loading generators…"
        Task { [self] in
            let r = try? await Shell.run("php", console + ["list", "--format=json"], cwd: root)
            statusBar.progress.stringValue = ""
            let cmds = Generators.makeCommands(fromListJSON: r?.stdout ?? "")
            guard !cmds.isEmpty else {
                let a = NSAlert(); a.messageText = "No make: commands available"
                a.informativeText = console == ["bin/console"] ? "Install MakerBundle: composer require --dev symfony/maker-bundle" : (r?.stderr ?? "")
                a.runModal(); return
            }
            palette.showList(over: window, title: "New \(console == ["artisan"] ? "Laravel" : "Symfony") Class", items: cmds.map { c in
                PaletteItem(title: c.name, subtitle: c.description, icon: "hammer") { [weak self] in
                    self?.runGenerator(console: console, command: c.name, root: root)
                }
            })
        }
    }

    private func runGenerator(console: [String], command: String, root: String) {
        let a = NSAlert()
        a.messageText = command
        a.informativeText = "Name (e.g. UserController, Order, CreateOrdersTable). Extra options can follow the name, e.g. `Order -mfc`."
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        a.accessoryView = tf
        a.addButton(withTitle: "Generate"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = tf
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let parts = tf.stringValue.split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return }
        statusBar.progress.stringValue = "Running \(command)…"
        statusBar.setBusy(true)
        Task {
            let r = try? await Shell.run("php", console + [command] + parts + ["--no-interaction"], cwd: root)
            statusBar.setBusy(false)
            statusBar.progress.stringValue = ""
            let out = (r?.stdout ?? "") + "\n" + (r?.stderr ?? "")
            let files = Generators.createdFiles(fromOutput: out, root: root).filter { FileManager.default.fileExists(atPath: $0) }
            fileTree.refresh(changedPaths: files.isEmpty ? [root + "/x"] : files)
            current.invalidateFileList()
            if let first = files.first {
                for f in files.dropFirst() { _ = openDocument(f, in: current, activate: false) }
                openFile(first)
                statusBar.progress.stringValue = "Created \(files.count) file(s)"
            } else {
                let b = NSAlert(); b.messageText = r?.succeeded == true ? "\(command) finished" : "\(command) failed"
                b.informativeText = String(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1500))
                b.runModal()
            }
        }
    }
}
