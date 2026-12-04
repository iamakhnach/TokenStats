import CSQLite
import Foundation

public enum UsageStoreError: Error, Equatable {
    case sqlite(Int32)
    case unsupportedSchema(Int64)
    case staleCheckpoint
    case invalidCheckpoint
    case invalidStoredValue
}

/// Use one instance per serialized importer or UI reader.
public final class UsageStore {
    private var retentionCutoff: Int64?
    private let database: OpaquePointer

    public init(url: URL) throws {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(
            url.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil
        )
        guard result == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw UsageStoreError.sqlite(result)
        }
        database = connection
        try check(sqlite3_busy_timeout(database, 5_000))
        try transaction {
            let version = try statement("PRAGMA user_version") { query in
                guard try query.next() else { throw UsageStoreError.invalidStoredValue }
                return query.integer(0)
            }
            let applicationID = try statement("PRAGMA application_id") { query in
                guard try query.next() else { throw UsageStoreError.invalidStoredValue }
                return query.integer(0)
            }
            let tokenStatsID = 0x544B5354
            guard applicationID == Int64(tokenStatsID) || applicationID == 0 else {
                throw UsageStoreError.unsupportedSchema(version)
            }
            switch version {
            case 0:
                let empty = try statement("SELECT 1 FROM sqlite_master LIMIT 1") { query in
                    try !query.next()
                }
                guard empty else { throw UsageStoreError.unsupportedSchema(version) }
                try execute(Self.initialSchema)
                try migratePricingFields()
                try migrateBillingFields()
            case 1:
                try statement("SELECT source, session_id, record_id, timestamp_ms FROM usage_event LIMIT 0") { query in
                    _ = try query.next()
                }
                try execute("ALTER TABLE checkpoint ADD COLUMN state TEXT")
                try migratePricingFields()
                try migrateBillingFields()
            case 2:
                try statement("SELECT source, stream_id, generation, position, state FROM checkpoint LIMIT 0") { query in
                    _ = try query.next()
                }
                try migratePricingFields()
                try migrateBillingFields()
            case 3, 4, 5, 6:
                guard applicationID == Int64(tokenStatsID) else {
                    throw UsageStoreError.unsupportedSchema(version)
                }
                if version == 3 { try migrateBillingFields() }
            default:
                throw UsageStoreError.unsupportedSchema(version)
            }
            if version < 5 { try migrateRequestInput() }
            if version < 6 { try migrateLocalFunding() }
            if applicationID == 0 { try execute("PRAGMA application_id = \(tokenStatsID)") }
        }
        try execute("PRAGMA journal_mode = WAL")
    }

    deinit { sqlite3_close(database) }

    public func checkpoint(source: String, streamID: String) throws -> ImportCheckpoint? {
        try statement("""
            SELECT generation, position, state FROM checkpoint WHERE source = ? AND stream_id = ?
            """) { query in
            try query.bind(source, at: 1)
            try query.bind(streamID, at: 2)
            guard try query.next(), let generation = query.string(0) else { return nil }
            return ImportCheckpoint(generation: generation, position: query.integer(1), state: query.string(2))
        }
    }

    /// The caller resolves source-specific revisions before submitting canonical rows.
    public func apply(
        _ events: [UsageEvent],
        source: String,
        streamID: String,
        expected: ImportCheckpoint?,
        next: ImportCheckpoint
    ) throws {
        guard !source.isEmpty, !streamID.isEmpty, !next.generation.isEmpty, next.position >= 0,
              events.allSatisfy({ $0.key.source == source }),
              expected?.generation != next.generation || next.position >= (expected?.position ?? 0)
        else { throw UsageStoreError.invalidCheckpoint }

        try transaction {
            guard try checkpoint(source: source, streamID: streamID) == expected else {
                throw UsageStoreError.staleCheckpoint
            }
            try statement(Self.upsertEvent) { query in
                for event in events where retentionCutoff.map({ event.timestampMilliseconds >= $0 }) ?? true {
                    try write(event, to: query)
                    try query.reset()
                }
            }
            try statement("""
                INSERT INTO checkpoint (source, stream_id, generation, position, state) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (source, stream_id) DO UPDATE SET
                    generation = excluded.generation, position = excluded.position, state = excluded.state
                """) { query in
                try query.bind(source, at: 1)
                try query.bind(streamID, at: 2)
                try query.bind(next.generation, at: 3)
                try query.bind(next.position, at: 4)
                try query.bind(next.state, at: 5)
                _ = try query.next()
            }
        }
    }

    public func event(for key: UsageKey) throws -> UsageEvent? {
        try statement("""
            SELECT \(Self.eventColumns) FROM usage_event
            WHERE source = ? AND session_id = ? AND record_id = ?
            """) { query in
            try query.bind(key.source, at: 1)
            try query.bind(key.sessionID, at: 2)
            try query.bind(key.recordID, at: 3)
            return try query.next() ? decodeEvent(query) : nil
        }
    }

    /// The visitor can read the row but must not mutate this store.
    public func visitEvents(from: Int64, until: Int64, _ visitor: (UsageEvent) throws -> Void) throws {
        try statement("""
            SELECT \(Self.eventColumns) FROM usage_event
            WHERE timestamp_ms >= ? AND timestamp_ms < ? ORDER BY timestamp_ms
            """) { query in
            try query.bind(from, at: 1)
            try query.bind(until, at: 2)
            while try query.next() { try visitor(decodeEvent(query)) }
        }
    }

    public func historyPage(from: Int64, until: Int64, offset: Int = 0, search: String = "",
                            filter: HistoryFilter = HistoryFilter()) throws
        -> (events: [UsageEvent], hasNext: Bool) {
        let terms = search.split(whereSeparator: \.isWhitespace).prefix(12)
        let fields = """
            lower(source || ' ' || coalesce(provider,'') || ' ' || coalesce(model,'') || ' ' ||
            coalesce(project,'') || ' ' || session_id || ' ' || funding || ' ' || record_id)
            """
        let structured = filter.columns
        let textClause = String(repeating: " AND instr(\(fields), ?) > 0", count: terms.count)
        let exactClause = structured.map { " AND \($0.0) = ?" }.joined()
        let categoryClause = filter.category.map { " AND \($0.column) > 0" } ?? ""
        let filters = textClause + exactClause + categoryClause
        return try statement("""
            SELECT \(Self.eventColumns) FROM usage_event
            WHERE timestamp_ms >= ? AND timestamp_ms < ?\(filters)
            ORDER BY timestamp_ms DESC, source, session_id, record_id LIMIT 501 OFFSET ?
            """) { query in
            try query.bind(from, at: 1)
            try query.bind(until, at: 2)
            for (index, term) in terms.enumerated() {
                try query.bind(String(term).lowercased(), at: Int32(index + 3))
            }
            for (index, item) in structured.enumerated() {
                try query.bind(item.1, at: Int32(terms.count + index + 3))
            }
            try query.bind(Int64(max(0, offset)), at: Int32(terms.count + structured.count + 3))
            var events: [UsageEvent] = []
            while try query.next() { events.append(try decodeEvent(query)) }
            let hasNext = events.count > 500
            if hasNext { events.removeLast() }
            return (events, hasNext)
        }
    }

    public func totalUsage(from: Int64, until: Int64) throws -> (events: Int64, tokens: Int64) {
        try statement("""
            SELECT count(*), coalesce(sum(coalesce(uncached_input, CASE WHEN funding = 'local' THEN reported_input END, 0)
                   + coalesce(cache_read, 0)
                   + coalesce(cache_write, 0) + coalesce(output, 0)), 0)
            FROM usage_event WHERE timestamp_ms >= ? AND timestamp_ms < ?
            """) { query in
            try query.bind(from, at: 1)
            try query.bind(until, at: 2)
            guard try query.next() else { return (0, 0) }
            return (query.integer(0), query.integer(1))
        }
    }

    /// Call on the same serialized owner as apply. The checkpoint may still advance over older input.
    public func setRetentionCutoff(_ cutoff: Int64?) throws {
        if let cutoff {
            try statement("DELETE FROM usage_event WHERE timestamp_ms < ?") { query in
                try query.bind(cutoff, at: 1)
                _ = try query.next()
            }
        }
        retentionCutoff = cutoff
    }

    public func backUp(to url: URL) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &handle,
                                   SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_EXCLUSIVE, nil)
        defer { sqlite3_close(handle) }
        try check(code)
        guard let handle, let backup = sqlite3_backup_init(handle, "main", database, "main")
        else { throw UsageStoreError.invalidStoredValue }
        let result = sqlite3_backup_step(backup, -1)
        let finished = sqlite3_backup_finish(backup)
        if result != SQLITE_DONE { try check(result) }
        try check(finished)
        try check(sqlite3_exec(handle, "PRAGMA journal_mode = DELETE", nil, nil, nil))
    }

    public func restore(from url: URL, preservingCurrentAt recovery: URL) throws {
        let ownPath = String(cString: sqlite3_db_filename(database, "main"))
        guard url.standardizedFileURL.resolvingSymlinksInPath().path !=
                URL(fileURLWithPath: ownPath).standardizedFileURL.resolvingSymlinksInPath().path
        else { throw UsageStoreError.invalidStoredValue }
        let manager = FileManager.default
        guard !manager.fileExists(atPath: url.path + "-wal"),
              !manager.fileExists(atPath: url.path + "-journal") else {
            throw UsageStoreError.invalidStoredValue
        }
        var source: OpaquePointer?
        let immutable = url.absoluteURL.absoluteString + "?immutable=1"
        let code = sqlite3_open_v2(immutable, &source, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        defer { sqlite3_close(source) }
        try check(code)
        guard let source else { throw UsageStoreError.invalidStoredValue }
        try check(sqlite3_exec(source, "PRAGMA trusted_schema = OFF; BEGIN", nil, nil, nil))
        func verify(_ sql: String, equals expected: String) throws {
            var handle: OpaquePointer?
            try check(sqlite3_prepare_v2(source, sql, -1, &handle, nil))
            guard let handle else { throw UsageStoreError.invalidStoredValue }
            defer { sqlite3_finalize(handle) }
            let query = Statement(handle: handle)
            guard try query.next(), query.string(0) == expected, try !query.next()
            else { throw UsageStoreError.invalidStoredValue }
        }
        try verify("PRAGMA application_id", equals: String(0x544B5354))
        let version = try self.schemaVersion(of: source)
        guard (3...6).contains(version) else { throw UsageStoreError.unsupportedSchema(version) }
        try verify("PRAGMA quick_check", equals: "ok")
        if version < 6 {
            let staged = recovery.deletingLastPathComponent().appendingPathComponent(".restore-" + UUID().uuidString + ".sqlite")
            let migrated = staged.appendingPathExtension("backup")
            defer {
                for candidate in [staged, migrated] {
                    try? manager.removeItem(at: candidate)
                    try? manager.removeItem(atPath: candidate.path + "-wal")
                    try? manager.removeItem(atPath: candidate.path + "-shm")
                }
            }
            // The read-only snapshot was validated above and has no live sidecars.
            try manager.copyItem(at: url, to: staged)
            let upgraded = try UsageStore(url: staged)
            try upgraded.backUp(to: migrated)
            try restore(from: migrated, preservingCurrentAt: recovery)
            return
        }
        try backUp(to: recovery)
        guard let backup = sqlite3_backup_init(database, "main", source, "main")
        else { throw UsageStoreError.invalidStoredValue }
        let result = sqlite3_backup_step(backup, -1)
        let finished = sqlite3_backup_finish(backup)
        if result != SQLITE_DONE { try check(result) }
        try check(finished)
    }

    private func schemaVersion(of handle: OpaquePointer) throws -> Int64 {
        var prepared: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &prepared, nil))
        guard let prepared else { throw UsageStoreError.invalidStoredValue }
        defer { sqlite3_finalize(prepared) }
        let query = Statement(handle: prepared)
        guard try query.next() else { throw UsageStoreError.invalidStoredValue }
        return query.integer(0)
    }

    private static let eventColumns = """
        source, session_id, record_id, timestamp_ms, provider, model, project, funding, quality,
        uncached_input, cache_read, cache_write, output, reasoning, cache_write_5m, cache_write_1h,
        web_search, web_fetch, reported_input, billing_amount, billing_currency, request_input
        """

    private func decodeEvent(_ query: Statement) throws -> UsageEvent {
        guard let source = query.string(0), let session = query.string(1), let id = query.string(2),
              let funding = query.string(7).flatMap(Funding.init(rawValue:)),
              let quality = query.string(8).flatMap(UsageQuality.init(rawValue:))
        else { throw UsageStoreError.invalidStoredValue }
        let billing: Money?
        if let amount = query.string(19), let currency = query.string(20) {
            guard validCurrency(currency), let value = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")),
                  validAmount(value) else { throw UsageStoreError.invalidStoredValue }
            billing = Money(value, currency: currency)
        } else { billing = nil }
        return UsageEvent(
            key: UsageKey(source: source, sessionID: session, recordID: id),
            timestampMilliseconds: query.integer(3),
            provider: query.string(4), model: query.string(5), project: query.string(6),
            funding: funding, quality: quality,
            tokens: TokenCounts(
                uncachedInput: query.optionalInteger(9), cacheRead: query.optionalInteger(10),
                cacheWrite: query.optionalInteger(11), output: query.optionalInteger(12),
                reasoning: query.optionalInteger(13), cacheWrite5m: query.optionalInteger(14),
                cacheWrite1h: query.optionalInteger(15), webSearch: query.optionalInteger(16),
                webFetch: query.optionalInteger(17), reportedInput: query.optionalInteger(18),
                requestInput: query.optionalInteger(21)
            ),
            billingAmount: billing
        )
    }

    private func migratePricingFields() throws {
        for column in ["cache_write_5m", "cache_write_1h", "web_search", "web_fetch"] {
            try execute("ALTER TABLE usage_event ADD COLUMN \(column) INTEGER CHECK (\(column) >= 0)")
        }
        try execute("PRAGMA user_version = 3")
    }

    private func migrateBillingFields() throws {
        try execute("ALTER TABLE usage_event ADD COLUMN reported_input INTEGER CHECK (reported_input >= 0)")
        try execute("ALTER TABLE usage_event ADD COLUMN billing_amount TEXT")
        try execute("ALTER TABLE usage_event ADD COLUMN billing_currency TEXT")
        try execute("PRAGMA user_version = 4")
    }

    private func migrateRequestInput() throws {
        try execute("ALTER TABLE usage_event ADD COLUMN request_input INTEGER CHECK (request_input >= 0)")
        try execute("PRAGMA user_version = 5")
    }

    private func migrateLocalFunding() throws {
        try execute(Self.eventTable("usage_event_v6", localFunding: true))
        try execute("""
            INSERT INTO usage_event_v6 (\(Self.eventColumns))
                SELECT \(Self.eventColumns) FROM usage_event;
            DROP TABLE usage_event;
            ALTER TABLE usage_event_v6 RENAME TO usage_event;
            CREATE INDEX usage_event_by_time ON usage_event(timestamp_ms);
            PRAGMA user_version = 6;
            """)
    }

    private func write(_ event: UsageEvent, to query: Statement) throws {
        try query.bind(event.key.source, at: 1)
        try query.bind(event.key.sessionID, at: 2)
        try query.bind(event.key.recordID, at: 3)
        try query.bind(event.timestampMilliseconds, at: 4)
        try query.bind(event.provider, at: 5)
        try query.bind(event.model, at: 6)
        try query.bind(event.project, at: 7)
        try query.bind(event.funding.rawValue, at: 8)
        try query.bind(event.quality.rawValue, at: 9)
        try query.bind(event.tokens.uncachedInput, at: 10)
        try query.bind(event.tokens.cacheRead, at: 11)
        try query.bind(event.tokens.cacheWrite, at: 12)
        try query.bind(event.tokens.output, at: 13)
        try query.bind(event.tokens.reasoning, at: 14)
        try query.bind(event.tokens.cacheWrite5m, at: 15)
        try query.bind(event.tokens.cacheWrite1h, at: 16)
        try query.bind(event.tokens.webSearch, at: 17)
        try query.bind(event.tokens.webFetch, at: 18)
        try query.bind(event.tokens.reportedInput, at: 19)
        if let charge = event.billingAmount {
            guard validAmount(charge.amount.value), validCurrency(charge.currency)
            else { throw UsageStoreError.invalidStoredValue }
            try query.bind(NSDecimalNumber(decimal: charge.amount.value).stringValue, at: 20)
            try query.bind(charge.currency, at: 21)
        } else {
            try query.bind(nil as String?, at: 20)
            try query.bind(nil as String?, at: 21)
        }
        try query.bind(event.tokens.requestInput, at: 22)
        _ = try query.next()
    }

    private func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try work()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(database, sql, nil, nil, nil))
    }

    private func statement<T>(_ sql: String, _ work: (Statement) throws -> T) throws -> T {
        var handle: OpaquePointer?
        try check(sqlite3_prepare_v2(database, sql, -1, &handle, nil))
        guard let handle else { throw UsageStoreError.invalidStoredValue }
        defer { sqlite3_finalize(handle) }
        return try work(Statement(handle: handle))
    }

    private static func eventTable(_ name: String, localFunding: Bool) -> String {
        let local = localFunding ? ", 'local'" : ""
        let extraColumns = localFunding ? """
            cache_write_5m INTEGER CHECK (cache_write_5m >= 0),
            cache_write_1h INTEGER CHECK (cache_write_1h >= 0),
            web_search INTEGER CHECK (web_search >= 0),
            web_fetch INTEGER CHECK (web_fetch >= 0),
            reported_input INTEGER CHECK (reported_input >= 0),
            billing_amount TEXT,
            billing_currency TEXT,
            request_input INTEGER CHECK (request_input >= 0),
            """ : ""
        return """
        CREATE TABLE \(name) (
            source TEXT NOT NULL CHECK (length(source) > 0),
            session_id TEXT NOT NULL CHECK (length(session_id) > 0),
            record_id TEXT NOT NULL CHECK (length(record_id) > 0),
            timestamp_ms INTEGER NOT NULL,
            provider TEXT,
            model TEXT,
            project TEXT,
            funding TEXT NOT NULL CHECK (funding IN ('subscription', 'api', 'free', 'unknown'\(local))),
            quality TEXT NOT NULL CHECK (quality IN ('exact', 'estimated', 'partial')),
            uncached_input INTEGER CHECK (uncached_input >= 0),
            cache_read INTEGER CHECK (cache_read >= 0),
            cache_write INTEGER CHECK (cache_write >= 0),
            output INTEGER CHECK (output >= 0),
            reasoning INTEGER CHECK (reasoning >= 0 AND reasoning <= output),
            \(extraColumns)
            PRIMARY KEY (source, session_id, record_id)
        ) WITHOUT ROWID;
        """
    }

    private static let initialSchema = eventTable("usage_event", localFunding: false) + "\n" + """
        CREATE INDEX usage_event_by_time ON usage_event(timestamp_ms);
        CREATE TABLE checkpoint (
            source TEXT NOT NULL,
            stream_id TEXT NOT NULL,
            generation TEXT NOT NULL,
            position INTEGER NOT NULL CHECK (position >= 0),
            state TEXT,
            PRIMARY KEY (source, stream_id)
        ) WITHOUT ROWID;
        """

    private static let upsertEvent = """
        INSERT INTO usage_event (\(eventColumns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (source, session_id, record_id) DO UPDATE SET
            timestamp_ms = excluded.timestamp_ms, provider = excluded.provider,
            model = excluded.model, project = excluded.project,
            funding = excluded.funding, quality = excluded.quality,
            uncached_input = excluded.uncached_input, cache_read = excluded.cache_read,
            cache_write = excluded.cache_write, output = excluded.output, reasoning = excluded.reasoning,
            cache_write_5m = excluded.cache_write_5m, cache_write_1h = excluded.cache_write_1h,
            web_search = excluded.web_search, web_fetch = excluded.web_fetch,
            reported_input = excluded.reported_input, billing_amount = excluded.billing_amount,
            billing_currency = excluded.billing_currency, request_input = excluded.request_input
        """
}

func check(_ code: Int32) throws {
    guard code == SQLITE_OK else { throw UsageStoreError.sqlite(code) }
}

struct Statement {
    let handle: OpaquePointer

    func bind(_ value: String?, at index: Int32) throws {
        guard let value else {
            try check(sqlite3_bind_null(handle, index))
            return
        }
        guard !value.utf8.contains(0), let length = Int32(exactly: value.utf8.count) else {
            throw UsageStoreError.invalidStoredValue
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try check(sqlite3_bind_text(handle, index, value, length, transient))
    }

    func bind(_ value: Int64?, at index: Int32) throws {
        if let value {
            try check(sqlite3_bind_int64(handle, index, value))
        } else {
            try check(sqlite3_bind_null(handle, index))
        }
    }

    func next() throws -> Bool {
        let code = sqlite3_step(handle)
        switch code {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw UsageStoreError.sqlite(code)
        }
    }

    func reset() throws {
        try check(sqlite3_reset(handle))
        try check(sqlite3_clear_bindings(handle))
    }

    func string(_ index: Int32) -> String? {
        sqlite3_column_text(handle, index).map { String(cString: $0) }
    }

    func integer(_ index: Int32) -> Int64 { sqlite3_column_int64(handle, index) }

    func optionalInteger(_ index: Int32) -> Int64? {
        sqlite3_column_type(handle, index) == SQLITE_NULL ? nil : integer(index)
    }
}
