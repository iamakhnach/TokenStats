import Foundation

public struct ImportReport: Codable {
    public var files = 0
    public var events = 0
    public var malformed = 0
    public var failures = 0
    public var errors: [String: Int] = [:]
    public init() {}

    mutating func record(_ error: Error) {
        failures += 1
        let code: String
        switch error {
        case ImportFailure.archiveUnavailable: code = "archive_unavailable"
        case ImportFailure.archiveReadFailed: code = "archive_read_failed"
        case ImportFailure.schema: code = "unsupported_source_schema"
        case ImportFailure.snapshotTooLarge: code = "snapshot_too_large"
        case UsageStoreError.sqlite(let value): code = "sqlite_\(value)"
        default: code = "import_error"
        }
        errors[code, default: 0] += 1
    }
}

enum ImportFailure: Error {
    case archiveUnavailable, archiveReadFailed, schema, snapshotTooLarge
}

public final class JSONLogImporter {
    private let store: UsageStore
    private let adapter: LogAdapter
    private let maxLineBytes = 8 * 1024 * 1024

    public init(store: UsageStore, source: LogSource) {
        self.store = store
        adapter = LogAdapter(source)
    }

    public func scan(_ roots: [URL]) -> ImportReport {
        var report = ImportReport()
        for root in Set(roots.map(\.standardizedFileURL)) {
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            if matches(root) {
                scanFile(root, report: &report)
                continue
            }
            var traversalErrors = 0
            guard let files = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles], errorHandler: { _, _ in
                    traversalErrors += 1
                    return true
                }
            ) else { continue }
            for case let file as URL in files where matches(file) {
                scanFile(file, report: &report)
            }
            for _ in 0..<traversalErrors { report.record(CocoaError(.fileReadUnknown)) }
        }
        return report
    }

    private func matches(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        switch adapter.source {
        case .codex: return name.hasPrefix("rollout-") && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"))
        case .claude: return name.hasSuffix(".jsonl")
        case .gemini: return name.hasPrefix("session-") && (name.hasSuffix(".jsonl") || name.hasSuffix(".json"))
        case .qwen: return name.hasSuffix(".jsonl") && url.deletingLastPathComponent().lastPathComponent == "chats"
        case .cline, .roo: return name == "ui_messages.json"
        case .copilot: return name.hasPrefix("copilot-usage-") && name.hasSuffix(".jsonl")
        }
    }

    private func scanFile(_ url: URL, report: inout ImportReport) {
        do {
            try autoreleasepool {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { return }
                if url.pathExtension == "json" { try importSnapshot(url, report: &report) }
                else { try importFile(url, report: &report) }
            }
        } catch { report.record(error) }
    }

    private func importSnapshot(_ url: URL, report: inout ImportReport) throws {
        let source = adapter.source.rawValue
        let stream = digest(Data(url.standardizedFileURL.path.utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let time = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.stringValue ?? ""
        let generation = "\(inode):\(size):\(time)"
        let expected = try store.checkpoint(source: source, streamID: stream)
        guard generation != expected?.generation else { return }

        let limit = 12 * 1024 * 1024
        guard size <= limit else { throw ImportFailure.snapshotTooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw ImportFailure.snapshotTooLarge }
        let decoded = try JSONSerialization.jsonObject(with: data)
        let rows: [UsageEvent]
        if adapter.source == .gemini {
            guard let root = decoded as? JSONObject, let messages = root["messages"] as? [JSONObject]
            else { throw ImportFailure.schema }
            var state = LogState()
            _ = adapter.event(root, state: &state)
            rows = messages.compactMap { adapter.event($0, state: &state) }
        } else {
            guard let messages = decoded as? [JSONObject] else { throw ImportFailure.schema }
            rows = EditorUsageParser(source: adapter.source).events(messages, in: url.deletingLastPathComponent().lastPathComponent)
        }

        // Rewritten task files are committed together with their revision marker.
        var changed: [UsageKey: UsageEvent] = [:]
        let migratedGemini = adapter.source == .gemini &&
            FileManager.default.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("jsonl").path)
        for row in rows {
            let previous = try changed[row.key] ?? store.event(for: row.key)
            if migratedGemini && previous != nil { continue }
            if previous != row { changed[row.key] = row }
        }
        try store.apply(Array(changed.values), source: source, streamID: stream, expected: expected,
                        next: ImportCheckpoint(generation: generation, position: Int64(data.count)))
        report.files += 1
        report.events += changed.count
    }

    private func importFile(_ url: URL, report: inout ImportReport) throws {
        let source = adapter.source.rawValue
        let generationVersion: String
        switch adapter.source {
        case .claude: generationVersion = "|claude-v2"
        case .codex: generationVersion = "|codex-v3"
        default: generationVersion = ""
        }
        let stream = digest(Data(url.path.utf8))
        let compressed = url.pathExtension == "zst"
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.stringValue ?? ""
        let device = (attrs[.systemNumber] as? NSNumber)?.stringValue ?? ""
        let created = (attrs[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let identity = "\(device):\(inode):\(created)\(generationVersion)"
        var expected = try store.checkpoint(source: source, streamID: stream)
        var generation = compressed ? "\(identity):\(size):\(modified)" : identity
        if compressed, expected?.generation == generation, expected?.state == "done" { return }

        var cursor = LogCursor()
        var offset: Int64 = 0
        var handle: FileHandle
        var process: Process?
        if compressed {
            let paths = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
            guard let binary = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            else { throw ImportFailure.archiveUnavailable }
            let pipe = Pipe()
            let reader = Process()
            reader.executableURL = URL(fileURLWithPath: binary)
            reader.arguments = ["-qdc", "--", url.path]
            reader.standardOutput = pipe
            reader.standardError = FileHandle.nullDevice
            try reader.run()
            process = reader
            handle = pipe.fileHandleForReading
        } else {
            handle = try FileHandle(forReadingFrom: url)
            if let expected, expected.generation.hasPrefix(identity + "|"),
               expected.position <= size, let state = expected.state,
               let saved = try? JSONDecoder().decode(LogCursor.self, from: Data(state.utf8)),
               try fingerprint(handle, at: expected.position) == saved.tail {
                generation = expected.generation
                offset = expected.position
                cursor = saved
            } else {
                generation = identity + "|" + UUID().uuidString
            }
            try handle.seek(toOffset: UInt64(offset))
        }
        defer {
            try? handle.close()
            if let process, process.isRunning { process.terminate(); process.waitUntilExit() }
        }

        let initialPosition = offset
        var pending: [String: UsageEvent] = [:]
        var line = Data()
        var lineOverflow = false
        var lineIgnored = false
        var position = offset

        func flush(final: Bool) throws {
            if compressed && !final && pending.isEmpty { return }
            if !compressed && position == (expected?.generation == generation ? expected?.position : nil) { return }
            let state: String?
            if compressed {
                state = final ? "done" : nil
            } else {
                cursor.tail = try fingerprint(handle, at: position)
                try handle.seek(toOffset: UInt64(offset))
                state = String(decoding: try JSONEncoder().encode(cursor), as: UTF8.self)
            }
            let next = ImportCheckpoint(generation: generation, position: position, state: state)
            try store.apply(Array(pending.values), source: source, streamID: stream, expected: expected, next: next)
            expected = next
            report.events += pending.count
            pending.removeAll(keepingCapacity: true)
        }

        if compressed { generation += "|" + UUID().uuidString }

        func accept(_ event: UsageEvent) throws {
            let key = event.key.sessionID + "\u{0}" + event.key.recordID
            let previous = try pending[key] ?? store.event(for: event.key)
            if let previous {
                // Older Claude snapshots may be encountered in archived copies.
                if adapter.source == .claude {
                    let merged = mergeClaude(previous, with: event)
                    if merged != previous { pending[key] = merged }
                } else if adapter.source == .codex, previous.tokens.requestInput == nil,
                          let requestInput = event.tokens.requestInput {
                    var enriched = previous
                    enriched.tokens.requestInput = requestInput
                    if enriched.tokens == event.tokens { pending[key] = enriched }
                } else if (adapter.source == .gemini || adapter.source == .qwen), event != previous {
                    pending[key] = event
                }
            } else {
                pending[key] = event
            }
        }

        func consumeLine() throws {
            if lineOverflow {
                report.malformed += 1
            } else if !lineIgnored, adapter.mightContainUsage(line) {
                if let row = (try? JSONSerialization.jsonObject(with: line)) as? JSONObject {
                    if let event = adapter.event(row, state: &cursor.state) { try accept(event) }
                } else { report.malformed += 1 }
            }
            lineOverflow = false
            lineIgnored = false
            line.removeAll(keepingCapacity: line.count < 64 * 1024)
        }

        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { return false }
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let end = chunk[start...].firstIndex(of: 10) ?? chunk.endIndex
                if adapter.source == .codex && !lineIgnored && !lineOverflow && line.isEmpty {
                    lineIgnored = CodexEnvelope.canSkip(chunk, from: start, to: end)
                }
                if !lineIgnored {
                    if !lineOverflow && line.count + end - start <= maxLineBytes {
                        line.append(contentsOf: chunk[start..<end])
                    } else { lineOverflow = true; line.removeAll(keepingCapacity: false) }
                }
                offset += Int64(end - start)
                guard end < chunk.endIndex else { break }
                offset += 1
                position = offset
                try consumeLine()
                start = end + 1
            }
            if pending.count >= 256 || position - (expected?.position ?? initialPosition) >= 8 * 1024 * 1024 {
                try flush(final: false)
            }
            return true
        }) {}
        if let process {
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw ImportFailure.archiveReadFailed }
            try consumeLine()
            position = offset
            generation = "\(identity):\(size):\(modified)"
        }
        if compressed || position != initialPosition {
            try flush(final: true)
            report.files += 1
        }
    }

    private func mergeClaude(_ old: UsageEvent, with new: UsageEvent) -> UsageEvent {
        func largest(_ first: Int64?, _ second: Int64?) -> Int64? {
            guard let first, let second else { return first ?? second }
            return max(first, second)
        }
        let tokens = TokenCounts(
            uncachedInput: largest(old.tokens.uncachedInput, new.tokens.uncachedInput),
            cacheRead: largest(old.tokens.cacheRead, new.tokens.cacheRead),
            cacheWrite: largest(old.tokens.cacheWrite, new.tokens.cacheWrite),
            output: largest(old.tokens.output, new.tokens.output),
            reasoning: largest(old.tokens.reasoning, new.tokens.reasoning),
            cacheWrite5m: largest(old.tokens.cacheWrite5m, new.tokens.cacheWrite5m),
            cacheWrite1h: largest(old.tokens.cacheWrite1h, new.tokens.cacheWrite1h),
            webSearch: largest(old.tokens.webSearch, new.tokens.webSearch),
            webFetch: largest(old.tokens.webFetch, new.tokens.webFetch)
        )
        return UsageEvent(
            key: old.key, timestampMilliseconds: min(old.timestampMilliseconds, new.timestampMilliseconds),
            provider: old.provider ?? new.provider, model: old.model ?? new.model,
            project: old.project ?? new.project, funding: old.funding,
            quality: tokens.uncachedInput != nil && tokens.cacheRead != nil && tokens.cacheWrite != nil
                && tokens.output != nil ? .exact : .partial, tokens: tokens
        )
    }

    private func fingerprint(_ handle: FileHandle, at position: Int64) throws -> String {
        let start = max(0, position - 256)
        try handle.seek(toOffset: UInt64(start))
        let count = position - start
        let bytes = count == 0 ? Data() : try handle.read(upToCount: Int(count)) ?? Data()
        return digest(bytes)
    }
}

private struct LogCursor: Codable {
    var state = LogState()
    var tail = ""
}
