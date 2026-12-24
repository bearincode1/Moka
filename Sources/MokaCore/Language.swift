import Foundation

/// Languages Moka knows about. Detection is by file name / extension.
public enum Language: String, Codable, CaseIterable, Sendable {
    case php, blade, twig, javascript, typescript, html, css, python, swift, json, yaml, markdown, xml, shell, sql, plain

    public static func detect(path: String) -> Language {
        let name = (path as NSString).lastPathComponent.lowercased()
        if name.hasSuffix(".blade.php") { return .blade }
        if name.hasSuffix(".html.twig") || name.hasSuffix(".twig") { return .twig }
        if name == ".env" || name.hasPrefix(".env.") { return .shell }
        if name == "dockerfile" || name == "makefile" { return .shell }
        switch (name as NSString).pathExtension {
        case "php", "phtml", "inc": return .php
        case "js", "mjs", "cjs", "jsx": return .javascript
        case "ts", "tsx", "mts", "cts": return .typescript
        case "html", "htm", "vue", "svelte": return .html
        case "css", "scss", "sass", "less": return .css
        case "py", "pyi", "pyw": return .python
        case "swift": return .swift
        case "json", "jsonc", "lock": return .json
        case "yml", "yaml", "neon": return .yaml
        case "md", "markdown": return .markdown
        case "xml", "xsd", "xlf", "svg", "dist": return .xml
        case "sh", "bash", "zsh": return .shell
        case "sql": return .sql
        default: return .plain
        }
    }

    /// LSP languageId.
    public var lspIdentifier: String {
        switch self {
        case .blade: return "blade"
        case .javascript: return "javascript"
        case .typescript: return "typescript"
        case .shell: return "shellscript"
        default: return rawValue
        }
    }

    /// LSP languageId of a file: React files have one of their own, and as plain TypeScript their tags are syntax errors.
    public func lspIdentifier(forPath path: String) -> String {
        switch (self, (path as NSString).pathExtension.lowercased()) {
        case (.typescript, "tsx"): return "typescriptreact"
        case (.javascript, "jsx"): return "javascriptreact"
        default: return lspIdentifier
        }
    }

    public var displayName: String {
        switch self {
        case .php: return "PHP"
        case .blade: return "Blade"
        case .twig: return "Twig"
        case .javascript: return "JavaScript"
        case .typescript: return "TypeScript"
        case .html: return "HTML"
        case .css: return "CSS"
        case .python: return "Python"
        case .swift: return "Swift"
        case .json: return "JSON"
        case .yaml: return "YAML"
        case .markdown: return "Markdown"
        case .xml: return "XML"
        case .shell: return "Shell"
        case .sql: return "SQL"
        case .plain: return "Plain Text"
        }
    }

    public var lineComment: String? {
        switch self {
        case .php, .javascript, .typescript, .css, .swift: return "//"
        case .python, .yaml, .shell: return "#"
        case .sql: return "--"
        default: return nil
        }
    }
}
