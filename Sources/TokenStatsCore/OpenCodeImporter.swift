import CSQLite
import Foundation

public struct OpenCodeImporter {
    public enum Flavor: String, Sendable { case opencode, kilo }

    private let store: UsageStore
    private let flavor: Flavor

    public init(store: UsageStore, flavor: Flavor = .opencode) {
        self.store = store
        self.flavor = flavor
    }

    public func scan(_ url: URL) -> ImportReport {
        var report = ImportReport()
        guard FileManager.default.fileExists(atPath: url.path) else { return report }
        do { try importDatabase(url, report: &report) }
        catch { report.record(error) }
        return report
    }

    private func importDatabase(_ url: URL, report: inout ImportReport) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(handle) }
        try check(result)
        guard let handle else { throw ImportFailure.schema }
        try check(sqlite3_busy_timeout(handle, 2_000))
        try check(sqlite3_exec(handle, "PRAGMA trusted_schema = OFF", nil, nil, nil))

        let source = flavor.rawValue
        let stream = digest(Data(url.standardizedFileURL.path.utf8))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.stringValue ?? ""
        let device = (attrs[.systemNumber] as? NSNumber)?.stringValue ?? ""
        let birth = (attrs[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0

        let latest = try reading(handle, """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('session_message', 'message')
            ORDER BY name DESC LIMIT 1
            """) { query -> Bool in
            guard try query.next() else { throw ImportFailure.schema }
            return query.string(0) == "session_message"
        }
        let table = latest ? "session_message" : "message"
        // Current Kilo stores V2 messages beside the session table, not session_v2.
        let session = latest && flavor == .opencode ? "session_v2" : "session"
        let generation = "\(device):\(inode):\(birth):\(table)"
        var expected = try store.checkpoint(source: source, streamID: stream)
        var watermark = expected?.generation == generation ? expected?.position ?? 0 : 0
        let minTime = max(0, watermark - 60_000)
        let type = latest ? "m.type IN ('assistant','compaction')" : "json_extract(clean, '$.role') = 'assistant'"
        let sql = """
            WITH candidates AS (
                SELECT m.id, m.session_id, m.time_created, m.time_updated, s.directory,
                       CASE WHEN json_valid(m.data) THEN m.data ELSE '{}' END AS clean
                FROM \(table) m LEFT JOIN \(session) s ON s.id = m.session_id
                WHERE m.time_updated >= ? AND \(type)
            )
            SELECT id, session_id, time_created, time_updated, directory,
                   COALESCE(json_extract(clean, '$.model.id'), json_extract(clean, '$.modelID')),
                   COALESCE(json_extract(clean, '$.model.providerID'), json_extract(clean, '$.providerID')),
                   json_extract(clean, '$.tokens.input'), json_extract(clean, '$.tokens.output'),
                   json_extract(clean, '$.tokens.reasoning'), json_extract(clean, '$.tokens.cache.read'),
                   json_extract(clean, '$.tokens.cache.write')
            FROM candidates WHERE json_type(clean, '$.tokens') = 'object'
            ORDER BY time_updated, id
            """
        var events: [UsageEvent] = []

        func flush() throws {
            guard !events.isEmpty else { return }
            let next = ImportCheckpoint(generation: generation, position: watermark)
            try store.apply(events, source: source, streamID: stream, expected: expected, next: next)
            expected = next
            report.events += events.count
            events.removeAll(keepingCapacity: true)
        }

        try reading(handle, sql) { query in
            try query.bind(minTime, at: 1)
            while try query.next() {
                guard let id = query.string(0), !id.isEmpty,
                      let sessionID = query.string(1), !sessionID.isEmpty else {
                    report.malformed += 1
                    continue
                }
                let output = query.count(8)
                let reasoning = query.count(9)
                let inclusive: Int64?
                if latest || flavor == .kilo, let output, let reasoning {
                    let sum = output.addingReportingOverflow(reasoning)
                    inclusive = sum.overflow ? nil : sum.partialValue
                } else { inclusive = latest || flavor == .kilo ? nil : output }
                let tokens = TokenCounts(
                    uncachedInput: query.count(7), cacheRead: query.count(10),
                    cacheWrite: query.count(11), output: inclusive,
                    reasoning: includedReasoning(reasoning, output: inclusive)
                )
                guard tokens.uncachedInput != nil || tokens.output != nil || tokens.reasoning != nil
                        || tokens.cacheRead != nil || tokens.cacheWrite != nil else {
                    report.malformed += 1
                    continue
                }
                let event = UsageEvent(
                    key: UsageKey(source: source, sessionID: sessionID, recordID: id),
                    timestampMilliseconds: query.integer(2), provider: query.string(6),
                    model: query.string(5), project: query.string(4), quality: .partial, tokens: tokens
                )
                watermark = max(watermark, query.integer(3))
                if try store.event(for: event.key) != event { events.append(event) }
                if events.count >= 256 { try flush() }
            }
        }
        if events.isEmpty, (expected?.generation != generation || expected?.position != watermark) {
            let next = ImportCheckpoint(generation: generation, position: watermark)
            try store.apply([], source: source, streamID: stream, expected: expected, next: next)
        }
        try flush()
        report.files += 1
    }

    private func reading<T>(_ database: OpaquePointer, _ sql: String, _ work: (Statement) throws -> T) throws -> T {
        var handle: OpaquePointer?
        try check(sqlite3_prepare_v2(database, sql, -1, &handle, nil))
        guard let handle else { throw ImportFailure.schema }
        defer { sqlite3_finalize(handle) }
        return try work(Statement(handle: handle))
    }
}

private extension Statement {
    func count(_ index: Int32) -> Int64? {
        guard sqlite3_column_type(handle, index) == SQLITE_INTEGER else { return nil }
        let value = integer(index)
        return value >= 0 ? value : nil
    }
}
