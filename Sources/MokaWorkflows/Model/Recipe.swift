import Foundation
import MokaCore

// MARK: - Recipe

public struct WorkflowRecipe: Codable, Equatable, Sendable {
    public var version: Int
    public var name: String
    public var description: String?
    public var inputs: [String: WorkflowInput]
    public var steps: [WorkflowNode]

    public init(version: Int, name: String, description: String?, inputs: [String: WorkflowInput], steps: [WorkflowNode]) {
        self.version = version
        self.name = name
        self.description = description
        self.inputs = inputs
        self.steps = steps
    }

    private enum Keys: String, CodingKey { case version, name, description, inputs, steps }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        version = try c.decode(Int.self, forKey: .version)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        inputs = try c.decodeIfPresent([String: WorkflowInput].self, forKey: .inputs) ?? [:]
        guard let s = try c.decodeIfPresent([WorkflowNode].self, forKey: .steps) else {
            throw RecipeDecodingError.missingField("steps", nodeID: nil)
        }
        steps = s
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(version, forKey: .version)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(description, forKey: .description)
        if !inputs.isEmpty { try c.encode(inputs, forKey: .inputs) }
        try c.encode(steps, forKey: .steps)
    }
}

public struct WorkflowInput: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case prompt, string, file }
    public var kind: Kind
    public var required: Bool
    public var defaultValue: String?

    public init(kind: Kind, required: Bool = false, defaultValue: String? = nil) {
        self.kind = kind
        self.required = required
        self.defaultValue = defaultValue
    }

    private enum Keys: String, CodingKey { case kind, required, defaultValue = "default" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? false
        defaultValue = try c.decodeIfPresent(String.self, forKey: .defaultValue)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(kind, forKey: .kind)
        if required { try c.encode(required, forKey: .required) }
        try c.encodeIfPresent(defaultValue, forKey: .defaultValue)
    }
}

extension WorkflowRecipe {
    public func node(_ id: String) -> WorkflowNode? {
        for n in steps { if let f = n.find(id) { return f } }
        return nil
    }

    public var allNodes: [WorkflowNode] { steps.flatMap { $0.allNodes() } }
}

// MARK: - Small value types

public enum Verdict: String, Codable, Sendable { case approved, changesRequested, passed, failed }

public enum JoinPolicy: String, Codable, Sendable { case all, allSettled, any }

public enum OnMaxIterations: String, Codable, Sendable {
    case pause, abort
    case continueRun = "continue"
}

public indirect enum JSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

public enum StopCondition: Codable, Equatable, Sendable {
    case verdict(Verdict, of: String?)
    case containsText(String, of: String?)
    case fileCheck(path: String, jsonPath: String, value: JSONValue)

    private enum Keys: String, CodingKey { case verdict, containsText, fileCheck, of }
    private enum FileKeys: String, CodingKey { case path, jsonPath, value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if [Keys.verdict, .containsText, .fileCheck].filter({ c.contains($0) }).count > 1 {
            throw RecipeDecodingError.multipleStopConditions
        }
        if let v = try c.decodeIfPresent(Verdict.self, forKey: .verdict) {
            self = .verdict(v, of: try c.decodeIfPresent(String.self, forKey: .of))
        } else if let t = try c.decodeIfPresent(String.self, forKey: .containsText) {
            self = .containsText(t, of: try c.decodeIfPresent(String.self, forKey: .of))
        } else if c.contains(.fileCheck) {
            let f = try c.nestedContainer(keyedBy: FileKeys.self, forKey: .fileCheck)
            self = .fileCheck(path: try f.decode(String.self, forKey: .path),
                              jsonPath: try f.decode(String.self, forKey: .jsonPath),
                              value: try f.decode(JSONValue.self, forKey: .value))
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "stopCondition needs one of verdict, containsText, fileCheck"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .verdict(let v, let of):
            try c.encode(v, forKey: .verdict)
            try c.encodeIfPresent(of, forKey: .of)
        case .containsText(let t, let of):
            try c.encode(t, forKey: .containsText)
            try c.encodeIfPresent(of, forKey: .of)
        case .fileCheck(let path, let jsonPath, let value):
            var f = c.nestedContainer(keyedBy: FileKeys.self, forKey: .fileCheck)
            try f.encode(path, forKey: .path)
            try f.encode(jsonPath, forKey: .jsonPath)
            try f.encode(value, forKey: .value)
        }
    }
}

// MARK: - Node structs

public struct StepNode: Codable, Equatable, Sendable {
    public var id: String
    public var title: String?
    public var description: String?
    public var role: String
    public var prompt: String
    public var profile: String?
    public var model: String?
    public var artifacts: [String: String]
    public var continueSession: Bool
    public var captureOutput: Bool
    public var allowQuestions: Bool
    /// `"allowQuestions": "always"`: the step must reply with its questions before it does the task (one round, as
    /// with `allowQuestions`). Implies `allowQuestions`. In a repeat, only on its first pass.
    public var requireQuestions: Bool
    /// A shell command that does the step instead of an agent when it renders to non-empty text (inputs, run and
    /// project values only); empty: the agent runs the step as written.
    public var command: String?
    /// The command's timeout; nil: `defaultCommandTimeout`.
    public var commandTimeoutSec: Int?

    public static let defaultCommandTimeout = 600

    public init(id: String, title: String? = nil, description: String? = nil, role: String, prompt: String,
                profile: String? = nil, model: String? = nil, artifacts: [String: String] = [:],
                continueSession: Bool = false, captureOutput: Bool = true, allowQuestions: Bool = false,
                requireQuestions: Bool = false, command: String? = nil, commandTimeoutSec: Int? = nil) {
        self.id = id; self.title = title; self.description = description
        self.role = role; self.prompt = prompt; self.profile = profile; self.model = model
        self.artifacts = artifacts; self.continueSession = continueSession
        self.captureOutput = captureOutput; self.allowQuestions = allowQuestions || requireQuestions
        self.requireQuestions = requireQuestions
        self.command = command; self.commandTimeoutSec = commandTimeoutSec
    }

    private enum Keys: String, CodingKey {
        case id, title, description, role, prompt, profile, model, artifacts
        case continueSession, captureOutput, allowQuestions, command, commandTimeoutSec
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try NodeFields.id(c, .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        role = try NodeFields.required(c, .role, id)
        prompt = try NodeFields.required(c, .prompt, id)
        profile = try c.decodeIfPresent(String.self, forKey: .profile)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        artifacts = try c.decodeIfPresent([String: String].self, forKey: .artifacts) ?? [:]
        continueSession = try c.decodeIfPresent(Bool.self, forKey: .continueSession) ?? false
        captureOutput = try c.decodeIfPresent(Bool.self, forKey: .captureOutput) ?? true
        // `true`, `false` or `"always"`.
        if let always = try? c.decodeIfPresent(String.self, forKey: .allowQuestions) {
            guard always == "always" else {
                throw DecodingError.dataCorruptedError(forKey: .allowQuestions, in: c, debugDescription:
                    "Step \(id): allowQuestions is true, false or \"always\", not \"\(always)\"")
            }
            (allowQuestions, requireQuestions) = (true, true)
        } else {
            allowQuestions = try c.decodeIfPresent(Bool.self, forKey: .allowQuestions) ?? false
            requireQuestions = false
        }
        command = try c.decodeIfPresent(String.self, forKey: .command)
        commandTimeoutSec = try c.decodeIfPresent(Int.self, forKey: .commandTimeoutSec)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encode(role, forKey: .role)
        try c.encode(prompt, forKey: .prompt)
        try c.encodeIfPresent(profile, forKey: .profile)
        try c.encodeIfPresent(model, forKey: .model)
        if !artifacts.isEmpty { try c.encode(artifacts, forKey: .artifacts) }
        if continueSession { try c.encode(continueSession, forKey: .continueSession) }
        if !captureOutput { try c.encode(captureOutput, forKey: .captureOutput) }
        if requireQuestions {
            try c.encode("always", forKey: .allowQuestions)
        } else if allowQuestions {
            try c.encode(allowQuestions, forKey: .allowQuestions)
        }
        try c.encodeIfPresent(command, forKey: .command)
        try c.encodeIfPresent(commandTimeoutSec, forKey: .commandTimeoutSec)
    }
}

public struct SequenceNode: Codable, Equatable, Sendable {
    public var id: String
    public var title: String?
    public var description: String?
    public var steps: [WorkflowNode]

    public init(id: String, title: String? = nil, description: String? = nil, steps: [WorkflowNode]) {
        self.id = id; self.title = title; self.description = description; self.steps = steps
    }

    private enum Keys: String, CodingKey { case id, title, description, steps }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try NodeFields.id(c, .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        steps = try NodeFields.required(c, .steps, id)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encode(steps, forKey: .steps)
    }
}

public struct ParallelNode: Codable, Equatable, Sendable {
    public var id: String
    public var title: String?
    public var description: String?
    public var branches: [WorkflowNode]
    public var joinPolicy: JoinPolicy

    public init(id: String, title: String? = nil, description: String? = nil,
                branches: [WorkflowNode], joinPolicy: JoinPolicy = .all) {
        self.id = id; self.title = title; self.description = description
        self.branches = branches; self.joinPolicy = joinPolicy
    }

    private enum Keys: String, CodingKey { case id, title, description, branches, joinPolicy }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try NodeFields.id(c, .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        branches = try NodeFields.required(c, .branches, id)
        joinPolicy = try c.decodeIfPresent(JoinPolicy.self, forKey: .joinPolicy) ?? .all
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encode(branches, forKey: .branches)
        if joinPolicy != .all { try c.encode(joinPolicy, forKey: .joinPolicy) }
    }
}

public struct RepeatNode: Codable, Equatable, Sendable {
    public var id: String
    public var title: String?
    public var description: String?
    public var steps: [WorkflowNode]
    public var maxIterations: Int
    public var stopCondition: StopCondition?
    public var onMaxIterations: OnMaxIterations

    public init(id: String, title: String? = nil, description: String? = nil, steps: [WorkflowNode],
                maxIterations: Int, stopCondition: StopCondition? = nil, onMaxIterations: OnMaxIterations = .pause) {
        self.id = id; self.title = title; self.description = description; self.steps = steps
        self.maxIterations = maxIterations; self.stopCondition = stopCondition
        self.onMaxIterations = onMaxIterations
    }

    private enum Keys: String, CodingKey {
        case id, title, description, steps, maxIterations, stopCondition, onMaxIterations
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try NodeFields.id(c, .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        steps = try NodeFields.required(c, .steps, id)
        maxIterations = try NodeFields.required(c, .maxIterations, id)
        stopCondition = try c.decodeIfPresent(StopCondition.self, forKey: .stopCondition)
        onMaxIterations = try c.decodeIfPresent(OnMaxIterations.self, forKey: .onMaxIterations) ?? .pause
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encode(steps, forKey: .steps)
        try c.encode(maxIterations, forKey: .maxIterations)
        try c.encodeIfPresent(stopCondition, forKey: .stopCondition)
        if onMaxIterations != .pause { try c.encode(onMaxIterations, forKey: .onMaxIterations) }
    }
}

public struct ApprovalNode: Codable, Equatable, Sendable {
    public var id: String
    public var title: String?
    public var description: String?
    public var artifacts: [String]
    public var reviseStep: String
    public var message: String?
    /// Where the gate is reviewed by default: here (nil, `local`) or in a draft pull/merge request (`draftPR`). The
    /// launch sheet's toggle starts from it; the run's choice is what counts.
    public var reviewIn: ReviewIn?

    public init(id: String, title: String? = nil, description: String? = nil,
                artifacts: [String], reviseStep: String, message: String? = nil, reviewIn: ReviewIn? = nil) {
        self.id = id; self.title = title; self.description = description
        self.artifacts = artifacts; self.reviseStep = reviseStep; self.message = message; self.reviewIn = reviewIn
    }

    private enum Keys: String, CodingKey { case id, title, description, artifacts, reviseStep, message, reviewIn }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try NodeFields.id(c, .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        artifacts = try NodeFields.required(c, .artifacts, id)
        reviseStep = try NodeFields.required(c, .reviseStep, id)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        reviewIn = try c.decodeIfPresent(ReviewIn.self, forKey: .reviewIn)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encode(artifacts, forKey: .artifacts)
        try c.encode(reviseStep, forKey: .reviseStep)
        try c.encodeIfPresent(message, forKey: .message)
        try c.encodeIfPresent(reviewIn, forKey: .reviewIn)
    }
}

/// Where an approval gate's documents are reviewed.
public enum ReviewIn: String, Codable, Sendable { case local, draftPR }

public struct CommandNode: Codable, Equatable, Sendable {
    public var id: String
    public var title: String?
    public var description: String?
    public var run: String
    public var timeoutSec: Int

    public init(id: String, title: String? = nil, description: String? = nil, run: String, timeoutSec: Int = 600) {
        self.id = id; self.title = title; self.description = description
        self.run = run; self.timeoutSec = timeoutSec
    }

    private enum Keys: String, CodingKey { case id, title, description, run, timeoutSec }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try NodeFields.id(c, .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        run = try NodeFields.required(c, .run, id)
        timeoutSec = try c.decodeIfPresent(Int.self, forKey: .timeoutSec) ?? 600
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encode(run, forKey: .run)
        if timeoutSec != 600 { try c.encode(timeoutSec, forKey: .timeoutSec) }
    }
}

public struct ReviewNode: Codable, Equatable, Sendable {
    public static let defaultBlocking = ["critical", "high", "medium"]

    public var id: String
    public var title: String?
    public var description: String?
    public var role: String
    public var blocking: [String]
    /// Earlier nodes (a test step, a lint command…) whose latest output and verdict the reviewer gets in its brief.
    public var checks: [String]
    /// How picky this review is; nil uses the project's level.
    public var level: ReviewLevel?

    public init(id: String, title: String? = nil, description: String? = nil, role: String,
                blocking: [String] = ReviewNode.defaultBlocking, checks: [String] = [], level: ReviewLevel? = nil) {
        self.id = id; self.title = title; self.description = description
        self.role = role; self.blocking = blocking; self.checks = checks; self.level = level
    }

    private enum Keys: String, CodingKey { case id, title, description, role, blocking, checks, level }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try NodeFields.id(c, .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        role = try NodeFields.required(c, .role, id)
        blocking = try c.decodeIfPresent([String].self, forKey: .blocking) ?? ReviewNode.defaultBlocking
        checks = try c.decodeIfPresent([String].self, forKey: .checks) ?? []
        level = (try? c.decodeIfPresent(ReviewLevel.self, forKey: .level)) ?? nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encode(role, forKey: .role)
        if blocking != ReviewNode.defaultBlocking { try c.encode(blocking, forKey: .blocking) }
        if !checks.isEmpty { try c.encode(checks, forKey: .checks) }
        try c.encodeIfPresent(level, forKey: .level)
    }
}

/// Required-field helpers that raise `RecipeDecodingError` naming the node.
enum NodeFields {
    static func id<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) throws -> String {
        guard let v = try c.decodeIfPresent(String.self, forKey: key) else {
            throw RecipeDecodingError.missingField(key.stringValue, nodeID: nil)
        }
        return v
    }

    static func required<T: Decodable, K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K, _ nodeID: String) throws -> T {
        guard let v = try c.decodeIfPresent(T.self, forKey: key) else {
            throw RecipeDecodingError.missingField(key.stringValue, nodeID: nodeID)
        }
        return v
    }
}

// MARK: - WorkflowNode

public indirect enum WorkflowNode: Codable, Equatable, Sendable {
    case step(StepNode)
    case sequence(SequenceNode)
    case parallel(ParallelNode)
    case loop(RepeatNode)
    case approval(ApprovalNode)
    case command(CommandNode)
    case review(ReviewNode)

    public var id: String {
        switch self {
        case .step(let n): return n.id
        case .sequence(let n): return n.id
        case .parallel(let n): return n.id
        case .loop(let n): return n.id
        case .approval(let n): return n.id
        case .command(let n): return n.id
        case .review(let n): return n.id
        }
    }

    public var title: String? {
        switch self {
        case .step(let n): return n.title
        case .sequence(let n): return n.title
        case .parallel(let n): return n.title
        case .loop(let n): return n.title
        case .approval(let n): return n.title
        case .command(let n): return n.title
        case .review(let n): return n.title
        }
    }

    public var displayTitle: String { title ?? id }

    /// The JSON `type` discriminator.
    public var typeName: String {
        switch self {
        case .step: return "step"
        case .sequence: return "sequence"
        case .parallel: return "parallel"
        case .loop: return "repeat"
        case .approval: return "approval"
        case .command: return "command"
        case .review: return "review"
        }
    }

    public var children: [WorkflowNode] {
        switch self {
        case .sequence(let n): return n.steps
        case .parallel(let n): return n.branches
        case .loop(let n): return n.steps
        case .step, .approval, .command, .review: return []
        }
    }

    /// Pre-order, self first.
    public func allNodes() -> [WorkflowNode] {
        [self] + children.flatMap { $0.allNodes() }
    }

    public func find(_ id: String) -> WorkflowNode? {
        if self.id == id { return self }
        for c in children { if let f = c.find(id) { return f } }
        return nil
    }

    private enum TypeKey: String, CodingKey { case type, id }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: TypeKey.self)
        let nodeID = try c.decodeIfPresent(String.self, forKey: .id)
        guard let type = try c.decodeIfPresent(String.self, forKey: .type) else {
            throw RecipeDecodingError.missingField("type", nodeID: nodeID)
        }
        switch type {
        case "step": self = .step(try StepNode(from: decoder))
        case "sequence": self = .sequence(try SequenceNode(from: decoder))
        case "parallel": self = .parallel(try ParallelNode(from: decoder))
        case "repeat": self = .loop(try RepeatNode(from: decoder))
        case "approval": self = .approval(try ApprovalNode(from: decoder))
        case "command": self = .command(try CommandNode(from: decoder))
        case "review": self = .review(try ReviewNode(from: decoder))
        default: throw RecipeDecodingError.unknownType(type, nodeID: nodeID)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: TypeKey.self)
        try c.encode(typeName, forKey: .type)
        switch self {
        case .step(let n): try n.encode(to: encoder)
        case .sequence(let n): try n.encode(to: encoder)
        case .parallel(let n): try n.encode(to: encoder)
        case .loop(let n): try n.encode(to: encoder)
        case .approval(let n): try n.encode(to: encoder)
        case .command(let n): try n.encode(to: encoder)
        case .review(let n): try n.encode(to: encoder)
        }
    }
}
