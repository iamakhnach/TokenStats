import Foundation
import TokenStatsCore

@main
struct UsageStoreChecks {
    static func main() throws {
        let checks = Self()
        try checks.testFixtureRoundTripsAcrossStoreReopen()
        try checks.testReplayAndUpdateUseSameKeyAndRejectStaleWriter()
        try checks.testInvalidEventRollsBackWholeBatchAndLeavesCheckpointForRetry()
        try checks.testSQLiteBackup()
        try checks.testModelsFeedPreservesVersionsAndSpecialRates()
        try checks.testBundledTariffsUseEventDate()
        try checks.testRetentionPreventsRestoringExpiredEventsOnReplay()
        try checks.testCodexContextEstimateRetainsBaseCost()
        try checks.testSubscriptionPaymentsInRange()
        try checks.testStructuredHistoryFilter()
        try checks.testLocalInferenceImportAndFinanceIsolation()
        print("11 storage and catalog checks passed")
    }

    func testFixtureRoundTripsAcrossStoreReopen() throws {
        try withDatabase { url in
            let fixture = try fixtureEvent()
            let next = ImportCheckpoint(generation: "file-1", position: 256)
            try UsageStore(url: url).apply(
                [fixture], source: fixture.key.source, streamID: "test", expected: nil, next: next
            )

            let reopened = try UsageStore(url: url)
            let saved = try unwrap(reopened.event(for: fixture.key))
            try equal(saved, fixture)
            try equal(saved.tokens.cacheRead, 0)
            try equal(saved.tokens.cacheWrite, nil)
            try equal(reopened.checkpoint(source: fixture.key.source, streamID: "test"), next)
        }
    }

    func testReplayAndUpdateUseSameKeyAndRejectStaleWriter() throws {
        try withDatabase { url in
            let firstWriter = try UsageStore(url: url)
            let secondWriter = try UsageStore(url: url)
            let fixture = try fixtureEvent()
            let first = ImportCheckpoint(generation: "file-1", position: 100)
            let second = ImportCheckpoint(generation: "file-1", position: 200)
            try firstWriter.apply([fixture], source: "fixture", streamID: "test", expected: nil, next: first)
            try expectError(.staleCheckpoint) {
                try secondWriter.apply([fixture], source: "fixture", streamID: "test", expected: nil, next: second)
            }

            let updated = UsageEvent(
                key: fixture.key, timestampMilliseconds: fixture.timestampMilliseconds,
                quality: .exact, tokens: TokenCounts(output: 50)
            )
            try secondWriter.apply([fixture, updated], source: "fixture", streamID: "test", expected: first, next: second)
            try equal(firstWriter.event(for: fixture.key), updated)
        }
    }

    func testInvalidEventRollsBackWholeBatchAndLeavesCheckpointForRetry() throws {
        try withDatabase { url in
            let store = try UsageStore(url: url)
            let fixture = try fixtureEvent()
            let previous = ImportCheckpoint(generation: "file-1", position: 64)
            let next = ImportCheckpoint(generation: "file-1", position: 512)
            try store.apply([], source: "fixture", streamID: "test", expected: nil, next: previous)
            let invalid = UsageEvent(
                key: UsageKey(source: "fixture", sessionID: "session-1", recordID: "invalid"),
                timestampMilliseconds: 0, quality: .exact,
                tokens: TokenCounts(output: 5, reasoning: 6)
            )
            try expectError(.sqlite(19)) {
                try store.apply([fixture, invalid], source: "fixture", streamID: "test", expected: previous, next: next)
            }
            try equal(store.event(for: fixture.key), nil)
            try equal(store.checkpoint(source: "fixture", streamID: "test"), previous)
            try store.apply([fixture], source: "fixture", streamID: "test", expected: previous, next: next)
            try equal(store.event(for: fixture.key), fixture)
        }
    }

    func testSQLiteBackup() throws {
        try withDatabase { url in
            let store = try UsageStore(url: url)
            let fixture = try fixtureEvent()
            let next = ImportCheckpoint(generation: "file-1", position: 256)
            try store.apply([fixture], source: fixture.key.source, streamID: "test", expected: nil, next: next)
            let backup = url.deletingLastPathComponent().appendingPathComponent("backup.sqlite")
            try store.backUp(to: backup)
            let copied = try UsageStore(url: backup)
            try equal(copied.event(for: fixture.key), fixture)
            try equal(copied.checkpoint(source: fixture.key.source, streamID: "test"), next)
            let empty = url.deletingLastPathComponent().appendingPathComponent("empty.sqlite")
            let emptyStore = try UsageStore(url: empty)
            let emptyBackup = url.deletingLastPathComponent().appendingPathComponent("empty-backup.sqlite")
            try emptyStore.backUp(to: emptyBackup)
            let recovery = url.deletingLastPathComponent().appendingPathComponent("recovery.sqlite")
            try store.restore(from: emptyBackup, preservingCurrentAt: recovery)
            try equal(store.event(for: fixture.key), nil)
            try equal(UsageStore(url: recovery).event(for: fixture.key), fixture)
            let legacy = url.deletingLastPathComponent().appendingPathComponent("legacy.sqlite")
            try UsageStore(url: recovery).backUp(to: legacy)
            let sqlite = Process()
            sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            sqlite.arguments = [legacy.path, """
                ALTER TABLE usage_event DROP COLUMN reported_input;
                ALTER TABLE usage_event DROP COLUMN billing_amount;
                ALTER TABLE usage_event DROP COLUMN billing_currency;
                ALTER TABLE usage_event DROP COLUMN request_input;
                PRAGMA user_version=3;
                """]
            try sqlite.run()
            sqlite.waitUntilExit()
            try equal(sqlite.terminationStatus, 0)
            let olderRecovery = url.deletingLastPathComponent().appendingPathComponent("before-v3.sqlite")
            try store.restore(from: legacy, preservingCurrentAt: olderRecovery)
            try equal(store.event(for: fixture.key), fixture)
            try equal(UsageStore(url: olderRecovery).event(for: fixture.key), nil)
        }
    }

    func testModelsFeedPreservesVersionsAndSpecialRates() throws {
        let seed = try PriceCatalog.bundled()
        let observation = 1_800_000_000_000 as Int64
        let first = Data("""
            {"openai":{"models":{"fixture-model":{"cost":{"input":2.5,"output":6,
             "cache_read":0.4,"tiers":[{"input":5,"output":9,"cache_read":1,
             "tier":{"type":"context","size":250000}}]}}}},
             "anthropic":{"models":{"claude-sonnet-4-6":{"cost":{"input":1,"output":2,"cache_write":1}}}}}
            """.utf8)
        let updated = try ModelsFeed.applying(first, to: seed, time: observation)
        let model = try unwrap(updated.prices.first { $0.model == "fixture-model" })
        try equal(model.source, ModelsFeed.url.absoluteString)
        try equal(model.tiers.last?.minimumInput, 250_001)
        try equal(model.tiers.first?.rates["input"]?.amount, DecimalValue(Decimal(string: "2.5")!))
        try equal(updated.prices.filter { $0.model == "claude-sonnet-4-6" },
                  seed.prices.filter { $0.model == "claude-sonnet-4-6" })
        let unchanged = try ModelsFeed.applying(first, to: updated, time: observation + 1)
        try equal(unchanged, updated)
        let second = Data("""
            {"openai":{"models":{"fixture-model":{"cost":{"input":3,"output":6}}}}}
            """.utf8)
        let changed = try ModelsFeed.applying(second, to: updated, time: observation + 1)
        try equal(changed.prices.filter { $0.model == "fixture-model" }.map(\.effectiveAt),
                  [observation, observation + 1])
    }

    func testBundledTariffsUseEventDate() throws {
        let catalog = try PriceCatalog.bundled()
        let calculator = PriceCalculator(catalog: catalog)
        let change: Int64 = 1_661_990_400_000 // 2022-09-01 00:00 UTC
        let event = UsageEvent(
            key: UsageKey(source: "fixture", sessionID: "test", recordID: "gpt-3"),
            timestampMilliseconds: change - 1, provider: "openai", model: "davinci",
            quality: .exact, tokens: TokenCounts(uncachedInput: 1_000_000, output: 1_000_000)
        )
        try equal(calculator.estimate(event).total, Money(120, currency: "USD"))
        try equal(calculator.estimate(event, at: change).total, Money(40, currency: "USD"))
        try equal(calculator.estimate(event, at: 1_600_000_000_000).missing, ["tariff"])

        let feed = Data("""
            {"google":{"models":{"gemini-2.5-pro":{"cost":{"input":1.25,"output":10,"cache_read":0.125}}}}}
            """.utf8)
        let updated = try ModelsFeed.applying(feed, to: catalog, time: 1_800_000_000_000)
        try equal(updated.prices.filter { $0.model == "gemini-2.5-pro" },
                  catalog.prices.filter { $0.model == "gemini-2.5-pro" })
    }

    func testRetentionPreventsRestoringExpiredEventsOnReplay() throws {
        try withDatabase { url in
            let store = try UsageStore(url: url)
            let fixture = try fixtureEvent()
            let source = fixture.key.source
            let first = ImportCheckpoint(generation: "gen", position: 100)
            let second = ImportCheckpoint(generation: "gen", position: 200)
            try store.apply([fixture], source: source, streamID: "test", expected: nil, next: first)
            try store.setRetentionCutoff(fixture.timestampMilliseconds + 1)
            try equal(store.event(for: fixture.key), nil)
            try store.apply([fixture], source: source, streamID: "test", expected: first, next: second)
            try equal(store.event(for: fixture.key), nil)
            try equal(store.checkpoint(source: source, streamID: "test"), second)
        }
    }

    func testCodexContextEstimateRetainsBaseCost() throws {
        let calculator = PriceCalculator(catalog: try PriceCatalog.bundled())
        let event = UsageEvent(
            key: UsageKey(source: "codex", sessionID: "test", recordID: "context"),
            timestampMilliseconds: 1_791_000_000_000, provider: "openai", model: "gpt-6.1-sol",
            quality: .exact, tokens: TokenCounts(uncachedInput: 200_000, cacheRead: 200_000, cacheWrite: 0,
                                               output: 100_000, reasoning: 50_000)
        )
        let estimate = calculator.estimate(event)
        try equal(estimate.missing, ["context"])
        try equal(estimate.total, nil)
        try equal(estimate.knownSubtotal, Money(Decimal(string: "1.42")!, currency: "USD"))
        let matched = UsageEvent(
            key: event.key, timestampMilliseconds: event.timestampMilliseconds,
            provider: "openai", model: "gpt-6.1-sol", quality: .partial,
            tokens: TokenCounts(uncachedInput: 200_000, cacheRead: 200_000, cacheWrite: 0,
                                output: 100_000, reasoning: 50_000, requestInput: 400_000)
        )
        try equal(calculator.estimate(matched).total, Money(Decimal(string: "2.34")!, currency: "USD"))

        try withDatabase { url in
            let store = try UsageStore(url: url)
            try store.apply([event], source: "codex", streamID: "test", expected: nil,
                            next: ImportCheckpoint(generation: "test", position: 1))
            let report = try FinanceReport.calculate(store: store, calculator: calculator, profile: .empty,
                                                     from: 0, until: event.timestampMilliseconds + 1)
            try equal(report.apiEstimatePartialEvents, 1)
            try equal(report.apiEstimateKnownSubtotal, estimate.knownSubtotal)
            try store.apply([matched], source: "codex", streamID: "test",
                            expected: ImportCheckpoint(generation: "test", position: 1),
                            next: ImportCheckpoint(generation: "test", position: 2))
            try equal(UsageStore(url: url).event(for: event.key), matched)
        }
    }

    func testSubscriptionPaymentsInRange() throws {
        try withDatabase { url in
            let store = try UsageStore(url: url)
            let day: Int64 = 86_400_000
            let plan = Subscription(
                id: "fixture", service: "Test", plan: "Example", start: day, end: 4 * day,
                timeZone: "UTC", periodUnit: .days, periodCount: 1, sources: ["fixture"],
                acceptUnknownFunding: false, prices: [
                    SubscriptionPrice(effectiveAt: day, price: Money(10, currency: "USD")),
                    SubscriptionPrice(effectiveAt: 3 * day, price: Money(15, currency: "USD"))
                ]
            )
            let profile = FinanceProfile(currency: "USD", rates: [], subscriptions: [plan], confirmedAPICharges: [])
            let report = try FinanceReport.calculate(
                store: store, calculator: PriceCalculator(catalog: PriceCatalog(prices: [])),
                profile: profile, from: day + 1, until: 5 * day
            )
            try equal(report.subscriptionPayments?.events, 2)
            try equal(report.subscriptionPayments?.knownSubtotal, Money(25, currency: "USD"))
            try equal(report.activeSubscriptions.count, 0)
        }
    }

    func testStructuredHistoryFilter() throws {
        try withDatabase { url in
            let store = try UsageStore(url: url)
            let fixture = try fixtureEvent()
            let revision = ImportCheckpoint(generation: "filter", position: 100)
            try store.apply([fixture], source: fixture.key.source, streamID: "filter", expected: nil, next: revision)
            var filter = HistoryFilter()
            filter.session = fixture.key.sessionID
            filter.model = fixture.model ?? ""
            filter.category = .output
            try equal(store.historyPage(from: 0, until: Int64.max, filter: filter).events, [fixture])
            filter.category = .cacheRead
            try equal(store.historyPage(from: 0, until: Int64.max, filter: filter).events, [])
            filter.category = nil
            filter.project = "unmatched"
            try equal(store.historyPage(from: 0, until: Int64.max, filter: filter).events, [])
        }
    }

    func testLocalInferenceImportAndFinanceIsolation() throws {
        try withDatabase { url in
            let store = try UsageStore(url: url)
            let directory = url.deletingLastPathComponent()
            let ollama = directory.appendingPathComponent("ollama.jsonl")
            let studio = directory.appendingPathComponent("studio.json")
            try Data("""
                {"done":false,"response":"fixture-fragment"}
                {"done":true,"model":"test:small","created_at":"2026-07-12T10:30:45.123456Z","prompt_eval_count":10,"prompt_eval_cached_count":4,"eval_count":2,"response":"fixture-secret"}
                {"done":true,"model":"bad","created_at":"bad","prompt_eval_count":10}
                """.utf8).write(to: ollama)
            try Data("""
                [{"id":"chatcmpl-fixture","model":"test/local","created":1783852245,
                  "usage":{"prompt_tokens":12,"completion_tokens":0},"choices":[{"message":{"content":"fixture-secret"}}]}]
                """.utf8).write(to: studio)
            let first = LocalUsageImporter(store: store, runtime: .ollama)
            let report = first.scan([ollama])
            try equal(report.events, 1)
            try equal(report.malformed, 1)
            try equal(first.scan([ollama]).events, 0)
            let copy = directory.appendingPathComponent("copy.jsonl")
            try FileManager.default.copyItem(at: ollama, to: copy)
            try equal(first.scan([copy]).events, 0)
            try equal(LocalUsageImporter(store: store, runtime: .lmStudio).scan([studio]).events, 1)
            var filter = HistoryFilter()
            filter.funding = .local
            let events = try UsageStore(url: url).historyPage(from: 0, until: Int64.max, filter: filter).events
            try equal(events.count, 2)
            let native = try unwrap(events.first { $0.key.source == "ollama" })
            try equal(native.tokens.uncachedInput, 6)
            try equal(native.tokens.cacheRead, 4)
            let compatible = try unwrap(events.first { $0.key.source == "lm-studio" })
            try equal(compatible.tokens.reportedInput, 12)
            try equal(compatible.tokens.cacheRead, nil)
            try equal(compatible.tokens.output, 0)
            try equal(String(decoding: JSONEncoder().encode(events), as: UTF8.self).contains("fixture-secret"), false)
            try equal(store.totalUsage(from: 0, until: Int64.max).tokens, 24)
            let finance = try FinanceReport.calculate(
                store: store, calculator: PriceCalculator(catalog: PriceCatalog(prices: [])),
                profile: .empty, from: 0, until: 1_800_000_000_000
            )
            try equal(finance.localUsage?.events, 2)
            try equal(finance.apiEstimateMissingEvents, 0)
            try equal(finance.apiEstimateKnownSubtotal, nil)
        }
    }

    private func fixtureEvent() throws -> UsageEvent {
        let url = try unwrap(Bundle.module.url(
            forResource: "usage-v1", withExtension: "json", subdirectory: "Fixtures"
        ))
        return try JSONDecoder().decode(UsageEvent.self, from: Data(contentsOf: url))
    }

    private func withDatabase(_ work: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try work(directory.appendingPathComponent("usage.sqlite"))
    }
}

private struct CheckFailure: Error {
    let line: UInt
}

private func equal<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) throws {
    guard actual == expected else { throw CheckFailure(line: line) }
}

private func unwrap<T>(_ value: T?, line: UInt = #line) throws -> T {
    guard let value else { throw CheckFailure(line: line) }
    return value
}

private func expectError(_ expected: UsageStoreError, line: UInt = #line, _ work: () throws -> Void) throws {
    do {
        try work()
    } catch let error as UsageStoreError {
        try equal(error, expected, line: line)
        return
    }
    throw CheckFailure(line: line)
}
