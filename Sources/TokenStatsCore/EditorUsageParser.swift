import Foundation

struct EditorUsageParser {
    let source: LogSource

    func events(_ rows: [JSONObject], in session: String) -> [UsageEvent] {
        var requests: [(ts: Int64, key: String, data: JSONObject)] = []
        var awaitingFinish: [Int] = []
        var collisions: [Int64: Int] = [:]

        for row in rows {
            guard row.field("type") == "say", let kind = row.field("say"),
                  kind == "api_req_started" || kind == "api_req_finished",
                  let payload = row["text"] as? String,
                  let data = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? JSONObject
            else { continue }
            let metadata = data.filter {
                ["tokensIn", "tokensOut", "cacheReads", "cacheWrites", "apiProtocol"].contains($0.key)
            }
            if kind == "api_req_finished" {
                if let index = awaitingFinish.popLast() {
                    requests[index].data.merge(metadata, uniquingKeysWith: { _, latest in latest })
                }
                continue
            }
            guard let timestamp = row.count("ts") else { continue }
            let ordinal = collisions[timestamp, default: 0]
            collisions[timestamp] = ordinal + 1
            awaitingFinish.append(requests.count)
            requests.append((timestamp, "\(timestamp):\(ordinal)", metadata))
        }

        return requests.compactMap { item in
            let read = item.data.count("cacheReads")
            let write = item.data.count("cacheWrites")
            let reportedInput = item.data.count("tokensIn")
            let output = item.data.count("tokensOut")
            let ordinary: Int64?
            if source == .roo, ["anthropic", "openai"].contains(item.data.field("apiProtocol") ?? ""), let reportedInput, let read, let write {
                ordinary = read <= reportedInput && write <= reportedInput - read ? reportedInput - read - write : nil
            } else if read == 0 && write == 0 {
                ordinary = reportedInput
            } else {
                // Older task files and Cline can mix inclusive and exclusive provider totals.
                ordinary = nil
            }
            guard reportedInput != nil || output != nil || read != nil || write != nil else { return nil }
            return UsageEvent(
                key: UsageKey(source: source.rawValue, sessionID: session, recordID: item.key),
                timestampMilliseconds: item.ts, quality: .partial,
                tokens: TokenCounts(uncachedInput: ordinary, cacheRead: read, cacheWrite: write, output: output,
                                    reportedInput: ordinary == nil ? reportedInput : nil)
            )
        }
    }
}
