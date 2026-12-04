import CoreFoundation
import Foundation

/// Imports saved final inference responses. The caller selects the runtime explicitly.
public struct LocalUsageImporter {
    public enum Runtime: String, Sendable {
        case ollama
        case lmStudio = "lm-studio"
    }

    private let store: UsageStore
    private let runtime: Runtime

    public init(store: UsageStore, runtime: Runtime) {
        self.store = store
        self.runtime = runtime
    }

    public func scan(_ files: [URL]) -> ImportReport {
        var report = ImportReport()
        for file in Set(files.map(\.standardizedFileURL)) {
            do {
                try autoreleasepool {
                    let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard attributes.isRegularFile == true, attributes.isSymbolicLink != true
                    else { throw ImportFailure.schema }
                    try importFile(file, report: &report)
                }
            } catch { report.record(error) }
        }
        return report
    }

    private func importFile(_ file: URL, report: inout ImportReport) throws {
        let stream = digest(Data(file.path.utf8))
        let expected = try store.checkpoint(source: runtime.rawValue, streamID: stream)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.stringValue ?? ""
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let generation = "\(inode):\(size):\(modified)"
        guard generation != expected?.generation else { return }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let limit = 12 * 1024 * 1024
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw ImportFailure.snapshotTooLarge }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let seconds = ISO8601DateFormatter()
        var updates: [UsageKey: UsageEvent] = [:]

        func process(_ object: Any) throws {
            guard let row = object as? JSONObject else { report.malformed += 1; return }
            if runtime == .ollama, completionFlag(row) == false { return }
            if runtime == .lmStudio, row.field("object") == "chat.completion.chunk",
               row.object("usage") == nil { return }
            let event: UsageEvent?
            switch runtime {
            case .ollama: event = ollama(row, fractional: fractional, seconds: seconds)
            case .lmStudio: event = lmStudio(row)
            }
            guard let event else { report.malformed += 1; return }
            if try (updates[event.key] ?? store.event(for: event.key)) == nil {
                updates[event.key] = event
            }
        }

        if ["jsonl", "ndjson"].contains(file.pathExtension.lowercased()) {
            for line in bytes.split(separator: 10) {
                guard line.contains(where: { $0 != 9 && $0 != 13 && $0 != 32 }) else { continue }
                if let object = try? JSONSerialization.jsonObject(with: Data(line)) { try process(object) }
                else { report.malformed += 1 }
            }
        } else {
            let root = try JSONSerialization.jsonObject(with: bytes)
            if let rows = root as? [Any] {
                for row in rows { try process(row) }
            } else { try process(root) }
        }

        try store.apply(Array(updates.values), source: runtime.rawValue, streamID: stream, expected: expected,
                        next: ImportCheckpoint(generation: generation, position: Int64(bytes.count)))
        report.files += 1
        report.events += updates.count
    }

    private func completionFlag(_ row: JSONObject) -> Bool? {
        guard let value = row["done"] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }

    private func ollama(_ row: JSONObject, fractional: ISO8601DateFormatter,
                        seconds: ISO8601DateFormatter) -> UsageEvent? {
        guard completionFlag(row) == true, let model = row.field("model"),
              let created = row.field("created_at"),
              let date = fractional.date(from: created) ?? seconds.date(from: created),
              let timestamp = Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded()) else { return nil }
        return event(model: model, timestamp: timestamp, id: model + "\u{0}" + created,
                     input: row.count("prompt_eval_count"), output: row.count("eval_count"),
                     cached: row.count("prompt_eval_cached_count"), reasoning: nil)
    }

    private func lmStudio(_ row: JSONObject) -> UsageEvent? {
        guard let model = row.field("model"), let id = row.field("id"), let created = row.count("created"),
              created < 253_402_300_800, let usage = row.object("usage") else { return nil }
        return event(model: model, timestamp: created * 1000, id: id,
                     input: usage.count("prompt_tokens"), output: usage.count("completion_tokens"),
                     cached: usage.object("prompt_tokens_details")?.count("cached_tokens"),
                     reasoning: usage.object("completion_tokens_details")?.count("reasoning_tokens"))
    }

    private func event(model: String, timestamp: Int64, id: String, input: Int64?, output: Int64?,
                       cached: Int64?, reasoning: Int64?) -> UsageEvent? {
        guard model.utf8.count <= 256, (0..<253_402_300_800_000).contains(timestamp),
              input != nil || output != nil else { return nil }
        let cacheRead = cached.flatMap { read in input.flatMap { $0 >= read ? read : nil } }
        let uncached = cacheRead.flatMap { read in input.map { $0 - read } }
        let tokens = TokenCounts(uncachedInput: uncached, cacheRead: cacheRead, output: output,
                                 reasoning: includedReasoning(reasoning, output: output),
                                 reportedInput: uncached == nil ? input : nil)
        let recordID = digest(Data(id.utf8))
        let key = UsageKey(source: runtime.rawValue, sessionID: "saved-responses", recordID: recordID)
        return UsageEvent(key: key, timestampMilliseconds: timestamp, provider: runtime.rawValue, model: model,
                          funding: .local, quality: input != nil && output != nil && cacheRead != nil ? .exact : .partial,
                          tokens: tokens)
    }
}
