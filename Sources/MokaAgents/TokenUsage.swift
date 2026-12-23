import Foundation

/// Arithmetic for the counts agents report. Agents control these numbers, so a report is trusted only when its counts
/// are whole and non-negative, and sums saturate at `Int`'s limits instead of trapping and taking the app down.
public enum TokenCount {
    /// A count an agent reported, or nil when it is not a whole, non-negative number that fits in `Int`.
    public static func reported(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, let count = Int(exactly: number.doubleValue), count >= 0 else { return nil }
        return count
    }

    /// Adds two reported counts, saturating instead of trapping on overflow.
    public static func adding(_ l: Int, _ r: Int) -> Int {
        let (sum, overflow) = l.addingReportingOverflow(r)
        guard !overflow else { return r > 0 ? .max : .min }
        return sum
    }

    /// Subtracts two reported counts, saturating instead of trapping on overflow.
    public static func subtracting(_ l: Int, _ r: Int) -> Int {
        let (diff, overflow) = l.subtractingReportingOverflow(r)
        guard !overflow else { return r > 0 ? .min : .max }
        return diff
    }
}

/// Token counts a provider reported. `input` is every input token the provider processed, cache reads and writes
/// included; `cachedInput` is the part of it that was read from the cache, never added on top of `input`.
public struct TokenUsage: Codable, Equatable, Hashable, Sendable {
    public var input: Int
    public var output: Int
    public var cachedInput: Int

    public init(input: Int = 0, output: Int = 0, cachedInput: Int = 0) {
        self.input = input; self.output = output; self.cachedInput = cachedInput
    }

    public var total: Int { TokenCount.adding(input, output) }
    public var isEmpty: Bool { input == 0 && output == 0 && cachedInput == 0 }

    /// The counts of one turn, from the `usage` of a prompt's result. Its input leaves out what the cache took part in.
    public init?(turn json: [String: Any]?) {
        guard let json else { return nil }
        func count(_ key: String) -> Int? { TokenCount.reported(json[key]) }
        guard let input = count("inputTokens"), let output = count("outputTokens") else { return nil }
        let read = count("cachedReadTokens") ?? 0
        self.init(input: TokenCount.adding(TokenCount.adding(input, read), count("cachedWriteTokens") ?? 0), output: output, cachedInput: read)
        if isEmpty { return nil }
    }

    public static func + (l: TokenUsage, r: TokenUsage) -> TokenUsage {
        TokenUsage(input: TokenCount.adding(l.input, r.input), output: TokenCount.adding(l.output, r.output),
                   cachedInput: TokenCount.adding(l.cachedInput, r.cachedInput))
    }
}

/// Context-window occupancy: the tokens a session currently holds and, when the agent reports it, the size of the
/// window they sit in. A snapshot of the conversation rather than work done, so it never adds to token totals.
public struct ContextUsage: Codable, Equatable, Hashable, Sendable {
    public var used: Int
    public var size: Int?

    public init(used: Int, size: Int? = nil) { self.used = used; self.size = size }
}

/// Turns what a provider reports into the counts of one turn.
///
/// An ACP `usage_update` is a snapshot of the whole session (the protocol documents its cost as cumulative), so the
/// turn's share is what the snapshot gained since the previous one, and a repeated snapshot adds nothing. Counts
/// that dropped mean the agent's counters restarted, so all of the new value belongs to the turn that reported it.
public struct TokenUsageTracker: Equatable, Sendable {
    /// The last cumulative snapshot; kept across turns and relaunches so a resumed session does not count its past.
    public private(set) var snapshot: TokenUsage?
    /// What the current turn reported so far.
    public private(set) var turn = TokenUsage()
    /// Every turn's counts since the session started.
    public private(set) var total: TokenUsage

    public init(snapshot: TokenUsage? = nil, total: TokenUsage = TokenUsage()) {
        self.snapshot = snapshot; self.total = total
    }

    /// Starts a new turn: what the previous one reported stays in `total`.
    public mutating func beginTurn() { turn = TokenUsage() }

    /// A cumulative session snapshot; returns what it added since the previous one.
    @discardableResult
    public mutating func apply(cumulative: TokenUsage) -> TokenUsage {
        let delta: TokenUsage
        if let s = snapshot, cumulative.input >= s.input, cumulative.output >= s.output {
            delta = TokenUsage(input: TokenCount.subtracting(cumulative.input, s.input),
                               output: TokenCount.subtracting(cumulative.output, s.output),
                               cachedInput: max(0, TokenCount.subtracting(cumulative.cachedInput, s.cachedInput)))
        } else {
            delta = cumulative
        }
        snapshot = cumulative
        return add(delta)
    }

    /// The counts of the turn that just ended, for an agent that reports them with the turn's result. What it already
    /// told in snapshots during the turn is not counted again.
    public mutating func apply(turn counts: TokenUsage) { if turn.isEmpty { _ = add(counts) } }

    /// A snapshot to start from without counting it (history replayed by `session/load`).
    public mutating func rebase(_ cumulative: TokenUsage) { snapshot = cumulative }

    private mutating func add(_ delta: TokenUsage) -> TokenUsage {
        turn = turn + delta
        total = total + delta
        return delta
    }
}

/// What an ACP `usage_update` reported: context-window occupancy, the cumulative session cost and, when the agent
/// reports them, cumulative session token counts.
public struct UsageReport: Equatable, Sendable {
    public var cost: Double?
    public var currency: String?
    public var context: ContextUsage?
    public var tokens: TokenUsage?

    public init(cost: Double? = nil, currency: String? = nil, context: ContextUsage? = nil, tokens: TokenUsage? = nil) {
        self.cost = cost; self.currency = currency; self.context = context; self.tokens = tokens
    }

    /// Parses a `usage_update`. Never fails: what the agent does not report stays nil.
    public init(json u: [String: Any]) {
        let cost = u["cost"] as? [String: Any]
        self.cost = (cost?["amount"] as? NSNumber)?.doubleValue
        self.currency = cost?["currency"] as? String
        func count(_ v: Any?) -> Int? { TokenCount.reported(v) }
        // `used` / `size` are the context window; a nested `context_window` is read the same way.
        let window = (u["context_window"] ?? u["contextWindow"]) as? [String: Any]
        if let used = count(window?["used"] ?? u["used"]) {
            context = ContextUsage(used: used, size: count(window?["size"] ?? u["size"]))
        }
        // Token counts are not among the protocol's own fields: an agent that reports them adds them to the update
        // or nests them under `tokens` / `usage`.
        let nested = (u["tokens"] ?? u["usage"]) as? [String: Any]
        /// A number among the token fields that is not a usable count: the report cannot be trusted, so none of its
        /// counts are taken rather than reading the one field as absent and understating the session.
        var unusable = false
        func field(_ names: [String]) -> Int? {
            for name in names {
                guard let raw = nested?[name] ?? u[name] else { continue }
                if let v = count(raw) { return v }
                if raw is NSNumber { unusable = true }
            }
            return nil
        }
        let input = field(["input_tokens", "inputTokens", "prompt_tokens", "promptTokens"])
        let output = field(["output_tokens", "outputTokens", "completion_tokens", "completionTokens"])
        let cached = field(["cached_input_tokens", "cachedInputTokens", "cache_read_input_tokens", "cacheReadInputTokens"])
        if !unusable, input != nil || output != nil {
            tokens = TokenUsage(input: input ?? 0, output: output ?? 0, cachedInput: cached ?? 0)
        }
    }
}
