public struct HistoryFilter: Equatable, Sendable {
    public enum TokenCategory: String, CaseIterable, Sendable {
        case input, reportedInput, output, cacheRead, cacheWrite, reasoning
    }

    public var source = ""
    public var provider = ""
    public var model = ""
    public var project = ""
    public var session = ""
    public var funding: Funding?
    public var category: TokenCategory?

    public init() {}

    var columns: [(String, String)] {
        [("source", source), ("provider", provider), ("model", model),
         ("project", project), ("session_id", session), ("funding", funding?.rawValue ?? "")]
            .filter { !$0.1.isEmpty }
    }
}

extension HistoryFilter.TokenCategory {
    var column: String {
        switch self {
        case .input: return "uncached_input"
        case .reportedInput: return "reported_input"
        case .output: return "output"
        case .cacheRead: return "cache_read"
        case .cacheWrite: return "cache_write"
        case .reasoning: return "reasoning"
        }
    }
}
