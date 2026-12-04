import CoreFoundation
import CryptoKit
import Foundation

public enum LogSource: String, Sendable {
    case codex, claude, gemini, qwen, cline, roo, copilot
}

struct LogState: Codable {
    var session: String?
    var project: String?
    var provider: String?
    var model: String?
    var total: Counters?
}

struct Counters: Codable, Equatable {
    let input: Int64?
    let read: Int64?
    let write: Int64?
    let output: Int64?
    let reasoning: Int64?

    init(_ data: JSONObject) {
        input = data.count("input_tokens")
        read = data.count("cached_input_tokens")
        write = data.count("cache_write_input_tokens")
        output = data.count("output_tokens")
        reasoning = data.count("reasoning_output_tokens")
    }

    var values: [Int64?] { [input, read, write, output, reasoning] }

    func difference(from previous: Counters?, last: Counters?) -> TokenCounts? {
        let prior = previous?.values ?? [0, 0, 0, 0, 0]
        let changes = zip(values, prior).map { current, old -> Int64? in
            guard let current, let old else { return nil }
            return current - old
        }
        guard !changes.contains(where: { ($0 ?? 0) < 0 }),
              changes.contains(where: { ($0 ?? 0) > 0 }) else { return nil }
        let input = changes[0].flatMap { input in
            changes[1].flatMap { read in read <= input ? input - read : nil }
        }
        // The last response describes the entire delta only when the counters agree.
        let requestInput = last?.values == changes && input != nil && changes[3] != nil
            ? last?.input : nil
        return TokenCounts(
            uncachedInput: input, cacheRead: changes[1], cacheWrite: changes[2],
            output: changes[3], reasoning: includedReasoning(changes[4], output: changes[3]),
            requestInput: requestInput
        )
    }
}

typealias JSONObject = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func object(_ key: String) -> JSONObject? { self[key] as? JSONObject }

    func field(_ key: String) -> String? {
        guard let value = self[key] as? String, !value.isEmpty,
              value.utf8.count <= 4_096, !value.utf8.contains(0) else { return nil }
        return value
    }

    func count(_ key: String) -> Int64? {
        guard let value = self[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              let count = Int64(value.stringValue), count >= 0 else { return nil }
        return count
    }
}

func includedReasoning(_ reasoning: Int64?, output: Int64?) -> Int64? {
    guard let reasoning else { return nil }
    if let output, reasoning > output { return nil }
    return reasoning
}

func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

final class LogAdapter {
    let source: LogSource
    let withFraction = ISO8601DateFormatter()
    let withoutFraction = ISO8601DateFormatter()
    private let markers: [Data]

    init(_ source: LogSource) {
        self.source = source
        let names: [String]
        switch source {
        case .codex: names = ["session_meta", "turn_context", "token_count"]
        case .claude: names = ["usage"]
        case .gemini: names = ["sessionId", "tokens"]
        case .qwen: names = ["usageMetadata"]
        case .cline, .roo: names = []
        case .copilot: names = ["tokenstats_copilot_usage_v1"]
        }
        markers = names.map { Data(("\"" + $0 + "\"").utf8) }
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    func mightContainUsage(_ line: Data) -> Bool {
        markers.contains { line.range(of: $0) != nil }
    }

    func event(_ row: JSONObject, state: inout LogState) -> UsageEvent? {
        switch source {
        case .codex: return codex(row, state: &state)
        case .claude: return claude(row)
        case .gemini: return gemini(row, state: &state)
        case .qwen: return qwen(row)
        case .cline, .roo: return nil
        case .copilot: return copilot(row)
        }
    }

    private func milliseconds(_ row: JSONObject) -> Int64? {
        guard let raw = row.field("timestamp"),
              let date = withFraction.date(from: raw) ?? withoutFraction.date(from: raw)
        else { return nil }
        return Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded())
    }

    private func codex(_ row: JSONObject, state: inout LogState) -> UsageEvent? {
        guard let payload = row.object("payload") else { return nil }
        switch row.field("type") {
        case "session_meta":
            let session = payload.field("id")
            if let current = state.session, let session, current != session { state = LogState() }
            state.session = session ?? state.session
            state.project = payload.field("cwd") ?? state.project
            state.provider = payload.field("model_provider") ?? state.provider
        case "turn_context":
            state.model = payload.field("model") ?? state.model
            state.project = payload.field("cwd") ?? state.project
        case "event_msg":
            guard payload.field("type") == "token_count", let info = payload.object("info"),
                  let data = info.object("total_token_usage"),
                  let session = state.session, let time = milliseconds(row) else { return nil }
            let current = Counters(data)
            guard current.values.contains(where: { $0 != nil }) else { return nil }
            let previous = state.total
            if let previous, zip(current.values, previous.values).contains(where: {
                guard let new = $0.0, let old = $0.1 else { return false }
                return new < old
            }) {
                // A reset has no reliable delta. Re-establish the baseline.
                state.total = current
                return nil
            }
            state.total = current
            guard let tokens = current.difference(from: previous, last: info.object("last_token_usage").map(Counters.init)) else { return nil }
            let identity = current.values.map { $0.map(String.init) ?? "-" }.joined(separator: ",")
            return UsageEvent(
                key: UsageKey(source: source.rawValue, sessionID: session, recordID: "\(time):\(identity)"),
                timestampMilliseconds: time, provider: state.provider, model: state.model,
                project: state.project, quality: .partial, tokens: tokens
            )
        default: break
        }
        return nil
    }

    private func gemini(_ row: JSONObject, state: inout LogState) -> UsageEvent? {
        let metadata = row.object("$set") ?? row
        state.session = metadata.field("sessionId") ?? state.session
        state.project = metadata.field("projectHash") ?? state.project
        guard row.field("type") == "gemini", let session = state.session,
              let id = row.field("id"), let time = milliseconds(row),
              let data = row.object("tokens") else { return nil }

        func sum(_ left: Int64?, _ right: Int64?) -> Int64? {
            guard let left, let right else { return nil }
            let result = left.addingReportingOverflow(right)
            return result.overflow ? nil : result.partialValue
        }
        let cached = data.count("cached")
        let ordinary = data.count("input").flatMap { input in
            cached.flatMap { cache in cache <= input ? input - cache : nil }
        }
        let thoughts = data.count("thoughts")
        let tokens = TokenCounts(
            uncachedInput: sum(ordinary, data.count("tool") ?? 0), cacheRead: cached,
            output: sum(data.count("output"), thoughts ?? 0), reasoning: thoughts
        )
        guard tokens.uncachedInput != nil || tokens.output != nil else { return nil }
        return UsageEvent(
            key: UsageKey(source: source.rawValue, sessionID: session, recordID: id),
            timestampMilliseconds: time, provider: "google", model: row.field("model"),
            project: state.project, quality: .partial, tokens: tokens
        )
    }

    private func qwen(_ row: JSONObject) -> UsageEvent? {
        guard row.field("type") == "assistant", let usage = row.object("usageMetadata"),
              let id = row.field("uuid"), let session = row.field("sessionId"),
              let time = milliseconds(row) else { return nil }
        let cached = usage.count("cachedContentTokenCount")
        let input = usage.count("promptTokenCount").flatMap { prompt in
            cached.flatMap { $0 <= prompt ? prompt - $0 : nil }
        }
        let reasoning = usage.count("thoughtsTokenCount")
        let output = usage.count("candidatesTokenCount").flatMap { visible -> Int64? in
            let sum = visible.addingReportingOverflow(reasoning ?? 0)
            return sum.overflow ? nil : sum.partialValue
        }
        guard input != nil || cached != nil || output != nil || reasoning != nil else { return nil }
        return UsageEvent(
            key: UsageKey(source: source.rawValue, sessionID: session, recordID: id),
            timestampMilliseconds: time, model: row.field("model"), project: row.field("cwd"),
            quality: .partial, tokens: TokenCounts(uncachedInput: input, cacheRead: cached,
                                                   output: output, reasoning: reasoning)
        )
    }

    private func copilot(_ row: JSONObject) -> UsageEvent? {
        guard row.field("type") == "tokenstats_copilot_usage_v1",
              let session = row.field("sessionId"), let key = row.field("eventId"),
              let time = milliseconds(row) else { return nil }
        let read = row.count("cacheReadTokens")
        let write = row.count("cacheWriteTokens")
        let output = row.count("outputTokens")
        // The event contract does not define whether input overlaps nonzero cache counts.
        let reported = row.count("inputTokens")
        let input = read == 0 && write == 0 ? reported : nil
        let reasoning = includedReasoning(row.count("reasoningTokens"), output: output)
        guard reported != nil || read != nil || write != nil || output != nil || reasoning != nil else { return nil }
        return UsageEvent(
            key: UsageKey(source: source.rawValue, sessionID: session, recordID: key),
            timestampMilliseconds: time, model: row.field("model"), quality: .partial,
            tokens: TokenCounts(uncachedInput: input, cacheRead: read, cacheWrite: write,
                                output: output, reasoning: reasoning, reportedInput: input == nil ? reported : nil)
        )
    }

    private func claude(_ row: JSONObject) -> UsageEvent? {
        guard row.field("type") == "assistant", let message = row.object("message"),
              let model = message.field("model"), model != "<synthetic>",
              let usage = message.object("usage"), let time = milliseconds(row),
              let session = row.field("sessionId"),
              let id = message.field("id") ?? row.field("requestId") else { return nil }
        let output = usage.count("output_tokens")
        let tokens = TokenCounts(
            uncachedInput: usage.count("input_tokens"), cacheRead: usage.count("cache_read_input_tokens"),
            cacheWrite: usage.count("cache_creation_input_tokens"), output: output,
            reasoning: includedReasoning(usage.object("output_tokens_details")?.count("thinking_tokens"), output: output),
            cacheWrite5m: usage.object("cache_creation")?.count("ephemeral_5m_input_tokens"),
            cacheWrite1h: usage.object("cache_creation")?.count("ephemeral_1h_input_tokens"),
            webSearch: usage.object("server_tool_use")?.count("web_search_requests"),
            webFetch: usage.object("server_tool_use")?.count("web_fetch_requests")
        )
        guard tokens.uncachedInput != nil || tokens.output != nil || tokens.cacheRead != nil || tokens.cacheWrite != nil
        else { return nil }
        return UsageEvent(
            key: UsageKey(source: source.rawValue, sessionID: session, recordID: id),
            timestampMilliseconds: time, provider: "anthropic", model: model,
            project: row.field("cwd"),
            quality: tokens.uncachedInput != nil && output != nil && tokens.cacheRead != nil
                && tokens.cacheWrite != nil ? .exact : .partial, tokens: tokens
        )
    }
}
