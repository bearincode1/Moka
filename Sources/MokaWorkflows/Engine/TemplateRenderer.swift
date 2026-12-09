import Foundation

public enum TemplateRef: Equatable, Sendable {
    case input(String), previousOutput, output(String), verdict(String), artifact(String), run(String), loop(String)
    /// A project value the run captured at launch (`{{project.testCommand}}`).
    case project(String)
}

public enum TemplateError: Error, Equatable { case unknown(String) }

public struct TemplateContext {
    public var inputs: [String: String]
    public var outputs: [String: String]
    public var verdicts: [String: Verdict]
    public var artifacts: [String: String]
    public var run: [String: String]
    public var loop: (iteration: Int, max: Int)?
    public var previousID: String?
    /// The project values the run captured at launch; a known key that is missing reads as "".
    public var project: [String: String]

    public init(inputs: [String: String], outputs: [String: String], verdicts: [String: Verdict],
                artifacts: [String: String], run: [String: String],
                loop: (iteration: Int, max: Int)?, previousID: String?, project: [String: String] = [:]) {
        self.project = project
        self.inputs = inputs
        self.outputs = outputs
        self.verdicts = verdicts
        self.artifacts = artifacts
        self.run = run
        self.loop = loop
        self.previousID = previousID
    }
}

public enum TemplateRenderer {
    public static let outputLimit = 50_000

    private static let pattern = try! NSRegularExpression(pattern: #"\{\{\s*([^}]+?)\s*\}\}"#)

    public static func references(in text: String) -> [TemplateRef] {
        tokens(in: text).map { parse($0.token) }
    }

    public static func render(_ text: String, _ ctx: TemplateContext) throws -> String {
        var result = ""
        var cursor = text.startIndex
        for (range, token) in tokens(in: text) {
            result += text[cursor..<range.lowerBound]
            result += try value(of: parse(token), token: token, ctx)
            cursor = range.upperBound
        }
        result += text[cursor...]
        return result
    }

    /// The `{{…}}` text of a reference, as a prompt spells it (`{{a.output}}`, `{{artifacts.plan}}`, `{{task}}`).
    public static func template(_ ref: TemplateRef) -> String {
        let token: String
        switch ref {
        case .input(let name): token = name
        case .previousOutput: token = "previous.output"
        case .output(let id): token = "\(id).output"
        case .verdict(let id): token = "\(id).verdict"
        case .artifact(let key): token = "artifacts.\(key)"
        case .run(let key): token = "run.\(key)"
        case .loop(let key): token = "loop.\(key)"
        case .project(let key): token = "project.\(key)"
        }
        return "{{\(token)}}"
    }

    /// Rewrites the node id inside every `{{id.output}}`, `{{id.verdict}}` and `{{steps.id.output}}`
    /// reference whose id is a key of `map`. Everything else, including text outside `{{…}}`, is left as is.
    static func renamingNodes(in text: String, _ map: [String: String]) -> String {
        var result = text
        let whole = NSRange(text.startIndex..., in: text)
        // Back to front, so replacing a later token never shifts the ranges of earlier ones.
        for m in pattern.matches(in: text, range: whole).reversed() {
            guard let r = Range(m.range(at: 1), in: text) else { continue }
            let token = String(text[r])
            var parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            switch parse(token) {
            case .output(let id) where parts.count == 3 && map[id] != nil: parts[1] = map[id]!
            case .output(let id) where map[id] != nil, .verdict(let id) where map[id] != nil: parts[0] = map[id]!
            default: continue
            }
            result.replaceSubrange(r, with: parts.joined(separator: "."))
        }
        return result
    }

    private static func tokens(in text: String) -> [(range: Range<String.Index>, token: String)] {
        let whole = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: whole).compactMap { m in
            guard let r = Range(m.range, in: text), let t = Range(m.range(at: 1), in: text) else { return nil }
            return (r, String(text[t]))
        }
    }

    private static func parse(_ token: String) -> TemplateRef {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        switch parts.count {
        case 2 where parts[0] == "previous" && parts[1] == "output": return .previousOutput
        case 2 where parts[0] == "artifacts": return .artifact(parts[1])
        case 2 where parts[0] == "run": return .run(parts[1])
        case 2 where parts[0] == "loop": return .loop(parts[1])
        case 2 where parts[0] == "project": return .project(parts[1])
        case 2 where parts[1] == "output": return .output(parts[0])
        case 2 where parts[1] == "verdict": return .verdict(parts[0])
        case 3 where parts[0] == "steps" && parts[2] == "output": return .output(parts[1])
        default: return .input(token)
        }
    }

    private static func value(of ref: TemplateRef, token: String, _ ctx: TemplateContext) throws -> String {
        switch ref {
        case .input(let name):
            guard let v = ctx.inputs[name] else { throw TemplateError.unknown(token) }
            return v
        case .previousOutput:
            guard let id = ctx.previousID else { return "" }
            return wrapped(id: id, ctx.outputs[id])
        case .output(let id): return wrapped(id: id, ctx.outputs[id])
        case .verdict(let id): return ctx.verdicts[id]?.rawValue ?? ""
        case .artifact(let key):
            guard let v = ctx.artifacts[key] else { throw TemplateError.unknown(token) }
            return v
        case .run(let key):
            guard let v = ctx.run[key] else { throw TemplateError.unknown(token) }
            return v
        case .project(let key):
            guard RecipeValidator.projectKeys.contains(key) else { throw TemplateError.unknown(token) }
            return ctx.project[key] ?? ""
        case .loop(let key):
            guard let loop = ctx.loop else { throw TemplateError.unknown(token) }
            switch key {
            case "iteration": return String(loop.iteration)
            case "max": return String(loop.max)
            default: throw TemplateError.unknown(token)
            }
        }
    }

    private static func wrapped(id: String, _ output: String?) -> String {
        guard var body = output else { return "" }
        if body.count > outputLimit {
            let dropped = body.count - outputLimit
            body = String(body.prefix(outputLimit)) + "…[truncated \(dropped) characters]"
        }
        return "<<<output of \(id)\n\(body)\n>>>"
    }
}
