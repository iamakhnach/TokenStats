import Foundation

public enum Funding: String, Codable, Sendable {
    case subscription, api, free, local, unknown
}

public enum UsageQuality: String, Codable, Sendable {
    case exact, estimated, partial
}

public struct TokenCounts: Codable, Equatable, Sendable {
    public let uncachedInput: Int64?
    public let cacheRead: Int64?
    public let cacheWrite: Int64?
    /// Includes reasoning when the provider supplies an inclusive output count.
    public let output: Int64?
    public let reasoning: Int64?
    public let cacheWrite5m: Int64?
    public let cacheWrite1h: Int64?
    public let webSearch: Int64?
    public let webFetch: Int64?
    /// Source-reported input when it is unknown whether cache is included.
    public let reportedInput: Int64?
    /// Prompt input of a single response, verified against the cumulative delta.
    public internal(set) var requestInput: Int64?

    public init(
        uncachedInput: Int64? = nil,
        cacheRead: Int64? = nil,
        cacheWrite: Int64? = nil,
        output: Int64? = nil,
        reasoning: Int64? = nil,
        cacheWrite5m: Int64? = nil,
        cacheWrite1h: Int64? = nil,
        webSearch: Int64? = nil,
        webFetch: Int64? = nil,
        reportedInput: Int64? = nil,
        requestInput: Int64? = nil
    ) {
        self.uncachedInput = uncachedInput
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.output = output
        self.reasoning = reasoning
        self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h
        self.webSearch = webSearch
        self.webFetch = webFetch
        self.reportedInput = reportedInput
        self.requestInput = requestInput
    }
}

public struct UsageKey: Codable, Hashable, Sendable {
    public let source: String
    public let sessionID: String
    public let recordID: String

    public init(source: String, sessionID: String, recordID: String) {
        self.source = source
        self.sessionID = sessionID
        self.recordID = recordID
    }
}

public struct UsageEvent: Codable, Equatable, Sendable {
    public let key: UsageKey
    public let timestampMilliseconds: Int64
    public let provider: String?
    public let model: String?
    public let project: String?
    public let funding: Funding
    public let quality: UsageQuality
    public internal(set) var tokens: TokenCounts
    /// Amount from an imported billing item, separate from API-equivalent estimates.
    public let billingAmount: Money?

    public init(
        key: UsageKey,
        timestampMilliseconds: Int64,
        provider: String? = nil,
        model: String? = nil,
        project: String? = nil,
        funding: Funding = .unknown,
        quality: UsageQuality,
        tokens: TokenCounts,
        billingAmount: Money? = nil
    ) {
        self.key = key
        self.timestampMilliseconds = timestampMilliseconds
        self.provider = provider
        self.model = model
        self.project = project
        self.funding = funding
        self.quality = quality
        self.tokens = tokens
        self.billingAmount = billingAmount
    }
}

public struct ImportCheckpoint: Equatable, Sendable {
    public let generation: String
    public let position: Int64
    public let state: String?

    public init(generation: String, position: Int64, state: String? = nil) {
        self.generation = generation
        self.position = position
        self.state = state
    }
}
