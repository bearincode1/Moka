import Foundation

/// The test command a project most likely uses, read from the files at its root: only offered to the user, never saved
/// or run by itself.
public enum TestCommandDetector {
    /// The first match, in order: a Makefile `test` target, `Package.swift`, a `package.json` test script (npm, pnpm or
    /// yarn by lockfile), Pest, PHPUnit, a pytest configuration, `Cargo.toml`, `go.mod`. Nil when none matches.
    public static func suggest(root: String) -> String? {
        let base = URL(fileURLWithPath: root)
        let exists = { (path: String) in FileManager.default.fileExists(atPath: base.appendingPathComponent(path).path) }
        let text = { (path: String) in try? String(contentsOf: base.appendingPathComponent(path), encoding: .utf8) }

        for name in ["Makefile", "makefile", "GNUmakefile"] {
            if let make = text(name),
               make.range(of: #"(?m)^test\s*:(?!=)"#, options: .regularExpression) != nil { return "make test" }
        }
        if exists("Package.swift") { return "swift build && swift test" }
        if let data = text("package.json").map({ Data($0.utf8) }),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let scripts = json["scripts"] as? [String: Any], scripts["test"] != nil {
            if exists("pnpm-lock.yaml") { return "pnpm test" }
            if exists("yarn.lock") { return "yarn test" }
            return "npm test"
        }
        if exists("vendor/bin/pest") { return "vendor/bin/pest" }
        if exists("vendor/bin/phpunit") { return "vendor/bin/phpunit" }
        if exists("pytest.ini") || exists("conftest.py")
            || text("pyproject.toml")?.contains("[tool.pytest") == true
            || text("setup.cfg")?.contains("[tool:pytest]") == true
            || text("tox.ini")?.contains("[pytest]") == true { return "pytest" }
        if exists("Cargo.toml") { return "cargo test" }
        if exists("go.mod") { return "go test ./..." }
        return nil
    }
}
