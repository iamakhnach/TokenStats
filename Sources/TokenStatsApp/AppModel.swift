import Foundation
import TokenStatsCore

struct UsageRange {
    let from: Int64
    let until: Int64

    static func latest(_ days: Int) -> UsageRange {
        let now = Date()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let first = calendar.date(byAdding: .day, value: 1 - days, to: today) ?? today
        return UsageRange(from: milliseconds(first), until: milliseconds(now) + 1)
    }

    static func year(ending now: Date = Date(), calendar: Calendar = .current) -> UsageRange {
        let first = calendar.date(byAdding: .year, value: -1, to: now) ?? now
        return UsageRange(from: milliseconds(first), until: milliseconds(now) + 1)
    }

    var previous: UsageRange {
        UsageRange(from: max(0, from - (until - from)), until: from)
    }
}

struct ViewSnapshot {
    let events: [UsageEvent]
    let hasMoreEvents: Bool
    let totals: (events: Int64, tokens: Int64)
    let finance: FinanceReport?
    let previous: FinanceReport?
    let prices: [ModelPrice]
    let currency: String
    let calculator: PriceCalculator
    let profile: FinanceProfile
    let history: [ModelPrice]
}

// AppKit state is main-thread confined. The store and file operations are confined to queue.
final class AppModel: @unchecked Sendable {
    static let automaticKey = "automaticPriceUpdates"
    static let themeKey = "appearance"
    static let languageKey = "language"
    static let menuKey = "menuMetric"
    static let codexKey = "codexPaths"
    static let claudeKey = "claudePaths"
    static let openCodeKey = "openCodePath"
    static let geminiKey = "geminiPaths"
    static let retentionKey = "retentionDays"

    let defaults: UserDefaults
    let folder: URL
    let offline: Bool
    private let importEnabled: Bool
    private let queue = DispatchQueue(label: "TokenStats.local", qos: .utility)
    private var store: UsageStore?
    private var lastRetentionCutoff: Int64?
    private var sinceLastUpdate = Date.distantPast
    private let fileManager = FileManager.default
    private var watcher: FileMonitor?
    private var scanning = false
    private var scanAgain = false
    private var feedTimer: Timer?
    private var retentionTimer: Timer?
    private var feedTask: Task<Void, Never>?
    private(set) var scanStatus = "idle"
    private(set) var priceStatus = "idle"
    private(set) var sourceFailures = 0
    private(set) var lastReports: [String: ImportReport] = [:]
    private(set) var lastScan: Date?
    private(set) var activeSources = Set<String>()
    private(set) var catalogRevision = 0
    private(set) var today: (events: Int64, tokens: Int64) = (0, 0)
    var onChange: (() -> Void)?

    init(folder: URL, defaults: UserDefaults, offline: Bool, importEnabled: Bool = true) {
        self.folder = folder
        self.defaults = defaults
        self.offline = offline
        self.importEnabled = importEnabled
        defaults.register(defaults: [Self.automaticKey: true, Self.themeKey: "system",
                                     Self.languageKey: "system", Self.menuKey: "icon"])
    }

    var databaseURL: URL { folder.appendingPathComponent("usage.sqlite") }
    var profileURL: URL { folder.appendingPathComponent("finance.json") }
    var catalogURL: URL { folder.appendingPathComponent("prices.json") }

    private func localStore() throws -> UsageStore {
        if let store { return store }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        let opened = try UsageStore(url: databaseURL)
        store = opened
        return opened
    }

    private func catalog() throws -> PriceCatalog {
        let seed = try PriceCatalog.bundled()
        guard fileManager.fileExists(atPath: catalogURL.path) else { return seed }
        return try seed.merging(PriceCatalog.read(CatalogFiles.read(catalogURL)))
    }

    private func profile() throws -> FinanceProfile {
        guard fileManager.fileExists(atPath: profileURL.path) else { return .empty }
        return try FinanceProfile.read(CatalogFiles.read(profileURL))
    }

    func paths() -> (codex: [URL], claude: [URL], gemini: [URL], openCode: URL) {
        let process = ProcessInfo.processInfo.environment
        let home = fileManager.homeDirectoryForCurrentUser
        func root(_ key: String, _ path: String) -> URL {
            if let value = process[key], !value.isEmpty { return URL(fileURLWithPath: value) }
            return home.appendingPathComponent(path)
        }
        let codexRoot = root("CODEX_HOME", ".codex")
        return (
            defaults.stringArray(forKey: Self.codexKey)?.map { URL(fileURLWithPath: $0) }
                ?? ["sessions", "archived_sessions"].map { codexRoot.appendingPathComponent($0) },
            defaults.stringArray(forKey: Self.claudeKey)?.map { URL(fileURLWithPath: $0) }
                ?? [root("CLAUDE_CONFIG_DIR", ".claude").appendingPathComponent("projects")],
            defaults.stringArray(forKey: Self.geminiKey)?.map { URL(fileURLWithPath: $0) }
                ?? [root("GEMINI_CLI_HOME", "").appendingPathComponent(".gemini/tmp")],
            defaults.string(forKey: Self.openCodeKey).map { URL(fileURLWithPath: $0) }
                ?? root("XDG_DATA_HOME", ".local/share").appendingPathComponent("opencode/opencode.db")
        )
    }

    private func additionalPaths() -> [(AdditionalSource, [URL])] {
        AdditionalSource.allCases.map { source in
            let paths = defaults.stringArray(forKey: source.settingKey)?.map { URL(fileURLWithPath: $0) }
                ?? source.defaultPaths
            return (source, paths)
        }
    }

    func startWatching() {
        watcher = nil
        guard importEnabled else { return }
        let paths = paths()
        let extras = additionalPaths().flatMap { $0.0.watchers(for: $0.1) }
        let watches = paths.codex + paths.claude + paths.gemini + [paths.openCode.deletingLastPathComponent()] + extras
        do { watcher = try FileMonitor(paths: watches) { [weak self] in self?.scan() } }
        catch { scanStatus = "watchError" }
        scan()
        scheduleRetention()
    }

    private func scheduleRetention() {
        retentionTimer?.invalidate()
        retentionTimer = nil
        guard importEnabled, defaults.integer(forKey: Self.retentionKey) > 0 else { return }
        let calendar = Calendar.current
        guard let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date())) else { return }
        retentionTimer = Timer.scheduledTimer(withTimeInterval: max(1, next.timeIntervalSinceNow + 1),
                                             repeats: false) { [weak self] _ in
            self?.scan()
            self?.scheduleRetention()
        }
        retentionTimer?.tolerance = 60
    }

    func scan() {
        guard importEnabled else { return }
        guard !scanning else { scanAgain = true; return }
        scanning = true
        scanStatus = "scanning"
        let paths = paths()
        let extras = additionalPaths()
        queue.async { [self] in
            let result = Result {
                let storage = try localStore()
                let cutoff = retentionCutoff()
                if lastRetentionCutoff != cutoff {
                    try storage.setRetentionCutoff(cutoff)
                    lastRetentionCutoff = cutoff
                }
                var reports = [
                    "codex": JSONLogImporter(store: storage, source: .codex).scan(paths.codex),
                    "claude": JSONLogImporter(store: storage, source: .claude).scan(paths.claude),
                    "gemini": JSONLogImporter(store: storage, source: .gemini).scan(paths.gemini),
                    "opencode": OpenCodeImporter(store: storage).scan(paths.openCode)
                ]
                for (source, paths) in extras { reports[source.rawValue] = source.scan(paths, into: storage) }
                let now = Date()
                let discovered = Set(reports.filter { $0.value.files > 0 && $0.value.failures == 0 }.keys)
                return (reports, discovered, now,
                        try storage.totalUsage(from: milliseconds(Calendar.current.startOfDay(for: now)),
                                               until: milliseconds(now) + 1))
            }
            DispatchQueue.main.async {
                self.scanning = false
                switch result {
                case let .success((reports, sources, scannedAt, totals)):
                    self.activeSources.formUnion(sources)
                    self.lastReports.merge(reports) { _, latest in latest }
                    self.lastScan = scannedAt
                    self.today = totals
                    let errors = reports.values.reduce(0) { $0 + $1.failures }
                    self.sourceFailures = errors
                    self.scanStatus = self.watcher == nil ? "watchError" : errors > 0 ? "sourceError" : "ready"
                case .failure: self.scanStatus = "databaseError"
                }
                self.onChange?()
                if self.scanAgain {
                    self.scanAgain = false
                    self.scan()
                }
            }
        }
        onChange?()
    }

    private func retentionCutoff() -> Int64? {
        let days = defaults.integer(forKey: Self.retentionKey)
        guard (1...3_660).contains(days) else { return nil }
        let calendar = Calendar.current
        return calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: Date())).map(milliseconds)
    }

    func setRetention(days: Int, completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            let previous = defaults.integer(forKey: Self.retentionKey)
            defaults.set(days, forKey: Self.retentionKey)
            let result = Result {
                let storage = try localStore()
                let cutoff = retentionCutoff()
                try storage.setRetentionCutoff(cutoff)
                lastRetentionCutoff = cutoff
            }
            if case .failure = result { defaults.set(previous, forKey: Self.retentionKey) }
            DispatchQueue.main.async {
                if case .success = result {
                    self.scheduleRetention()
                    completion(true)
                } else { completion(false) }
            }
        }
    }

    func snapshot(range: UsageRange, compare: Bool, completion: @escaping (Result<ViewSnapshot, Error>) -> Void) {
        queue.async { [self] in
            let result = Result {
                let db = try localStore()
                let from = range.from
                let until = range.until
                let catalog = try catalog()
                let profile = try profile()
                var latest: [String: ModelPrice] = [:]
                for price in catalog.prices where price.effectiveAt <= milliseconds(Date()) {
                    let key = price.provider + "/" + price.model
                    if latest[key].map({ $0.effectiveAt < price.effectiveAt }) ?? true { latest[key] = price }
                }
                let calculator = PriceCalculator(catalog: catalog)
                let finance = try FinanceReport.calculate(
                    store: db, calculator: calculator, profile: profile, from: from, until: until
                )
                let prior = range.previous
                let previous = compare && prior.from < prior.until ? try FinanceReport.calculate(
                    store: db, calculator: calculator, profile: profile, from: prior.from, until: prior.until
                ) : nil
                let history = try db.historyPage(from: from, until: until)
                return ViewSnapshot(events: history.events, hasMoreEvents: history.hasNext,
                                    totals: try db.totalUsage(from: from, until: until), finance: finance, previous: previous,
                                    prices: latest.values.sorted { ($0.provider, $0.model) < ($1.provider, $1.model) },
                                    currency: profile.currency, calculator: calculator,
                                    profile: profile, history: catalog.prices)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func history(range: UsageRange, page: Int, search: String, filter: HistoryFilter = HistoryFilter(),
                 completion: @escaping (Result<(events: [UsageEvent], hasNext: Bool), Error>) -> Void) {
        queue.async { [self] in
            let rows = Result { try localStore().historyPage(from: range.from, until: range.until, offset: page * 500, search: search, filter: filter) }
            DispatchQueue.main.async { completion(rows) }
        }
    }

    func notificationReport(_ completion: @escaping (FinanceReport?) -> Void) {
        queue.async { [self] in
            let report = try? {
                let storage = try localStore()
                let prices = try catalog()
                let current = Date()
                let today = Calendar.current.startOfDay(for: current)
                return try FinanceReport.calculate(
                    store: storage, calculator: PriceCalculator(catalog: prices), profile: profile(),
                    from: milliseconds(today), until: milliseconds(current) + 1
                )
            }()
            DispatchQueue.main.async { completion(report) }
        }
    }

    func scheduleUpdates() {
        feedTimer?.invalidate()
        feedTimer = nil
        guard defaults.bool(forKey: Self.automaticKey), !offline else { return }
        refreshPrices(force: false)
        feedTimer = Timer.scheduledTimer(withTimeInterval: 3_600, repeats: true) { [weak self] _ in
            self?.refreshPrices(force: false)
        }
        feedTimer?.tolerance = 300
    }

    func stop() {
        watcher = nil
        feedTimer?.invalidate()
        retentionTimer?.invalidate()
        feedTask?.cancel()
    }

    func refreshPrices(force: Bool) {
        guard !offline, feedTask == nil else { return }
        let now = Date()
        if !force {
            let success = defaults.object(forKey: "lastSuccessfulCatalogRefresh") as? Date ?? .distantPast
            if (0..<86_400).contains(now.timeIntervalSince(success)) ||
                (0..<3_600).contains(now.timeIntervalSince(sinceLastUpdate)) { return }
        }
        sinceLastUpdate = now
        priceStatus = "updating"
        feedTask = Task { [weak self] in
            guard let self else { return }
            do {
                let original = try await withCheckedThrowingContinuation { (reply: CheckedContinuation<PriceCatalog, Error>) in
                    self.queue.async {
                        reply.resume(with: Result {
                            _ = try self.localStore()
                            return try self.catalog()
                        })
                    }
                }
                let downloaded = try await ModelsFeed.refresh(history: original, time: milliseconds(now))
                try Task.checkCancellation()
                let changed = try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Bool, Error>) in
                    self.queue.async {
                        reply.resume(with: Result {
                            let latest = try self.catalog()
                            let combined = try latest.merging(downloaded)
                            guard combined != latest else { return false }
                            try CatalogFiles.save(combined, to: self.catalogURL)
                            return true
                        })
                    }
                }
                await MainActor.run {
                    self.defaults.set(Date(), forKey: "lastSuccessfulCatalogRefresh")
                    if changed { self.catalogRevision += 1 }
                    self.endFeed("updated")
                }
            } catch {
                await MainActor.run { self.endFeed("priceError") }
            }
        }
        onChange?()
    }

    private func endFeed(_ status: String) {
        feedTask = nil
        priceStatus = status
        onChange?()
    }

    func readProfile(_ completion: @escaping (Result<FinanceProfile, Error>) -> Void) {
        queue.async { [self] in
            let result = Result { try profile() }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func updateProfile(_ change: @escaping (FinanceProfile) throws -> FinanceProfile,
                       completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            let success = Result {
                _ = try localStore()
                let result = try change(profile())
                try result.validatedData().write(to: profileURL, options: .atomic)
            }
            DispatchQueue.main.async {
                if case .success = success { completion(true) }
                else { completion(false) }
            }
        }
    }

    func createPrice(_ price: ModelPrice, completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            let result = Result {
                _ = try localStore()
                let merged = try catalog().merging(PriceCatalog(prices: [price]))
                try CatalogFiles.save(merged, to: catalogURL)
            }
            DispatchQueue.main.async {
                if case .success = result { completion(true) }
                else { completion(false) }
            }
        }
    }

    func importCursor(_ files: [URL], completion: @escaping (ImportReport?) -> Void) {
        importResponses(source: "cursor", completion: completion) { storage in
            CursorBillingImporter(store: storage).scan(files)
        }
    }

    func importLocal(_ files: [URL], runtime: LocalUsageImporter.Runtime, completion: @escaping (ImportReport?) -> Void) {
        importResponses(source: runtime.rawValue, completion: completion) { storage in
            LocalUsageImporter(store: storage, runtime: runtime).scan(files)
        }
    }

    private func importResponses(source: String, completion: @escaping (ImportReport?) -> Void,
                                 scan: @escaping @Sendable (UsageStore) -> ImportReport) {
        queue.async { [self] in
            let result = try? {
                let storage = try localStore()
                let report = scan(storage)
                let now = Date()
                let totals = try storage.totalUsage(from: milliseconds(Calendar.current.startOfDay(for: now)),
                                                    until: milliseconds(now) + 1)
                return (report, totals)
            }()
            DispatchQueue.main.async {
                if let (report, totals) = result {
                    self.lastReports[source] = report
                    self.today = totals
                    self.onChange?()
                    completion(report)
                } else { completion(nil) }
            }
        }
    }

    func install(_ input: URL, asProfile: Bool, completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            let works = (try? installFile(input, asProfile: asProfile)) != nil
            DispatchQueue.main.async { completion(works) }
        }
    }

    private func installFile(_ input: URL, asProfile: Bool) throws {
        _ = try localStore()
        let data = try CatalogFiles.read(input)
        if asProfile {
            _ = try FinanceProfile.read(data)
            try data.write(to: profileURL, options: .atomic)
        } else {
            let merged = try catalog().merging(PriceCatalog.read(data))
            try CatalogFiles.save(merged, to: catalogURL)
        }
    }

    func restore(_ url: URL, completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            let success = (try? restoreFile(url)) != nil
            DispatchQueue.main.async { completion(success) }
        }
    }

    private func restoreFile(_ url: URL) throws {
        let current = try localStore()
        let snapshots = folder.appendingPathComponent("Recovery", isDirectory: true)
        try fileManager.createDirectory(at: snapshots, withIntermediateDirectories: true)
        let recovery = snapshots.appendingPathComponent("before-restore-" + UUID().uuidString + ".sqlite")
        try current.restore(from: url, preservingCurrentAt: recovery)
        let cutoff = retentionCutoff()
        try current.setRetentionCutoff(cutoff)
        lastRetentionCutoff = cutoff
    }

    func write(_ url: URL, action: String, range: UsageRange, completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            let success = (try? writeFile(url, action: action, range: range)) != nil
            DispatchQueue.main.async { completion(success) }
        }
    }

    private func writeFile(_ url: URL, action: String, range: UsageRange) throws {
        let db = try localStore()
        let temp = url.deletingLastPathComponent().appendingPathComponent(".tokenstats-" + UUID().uuidString)
        defer { try? fileManager.removeItem(at: temp) }
        if action == "backup" { try db.backUp(to: temp) }
        else { try export(db, to: temp, csv: action == "csv", range: range) }
        if fileManager.fileExists(atPath: url.path) {
            _ = try fileManager.replaceItemAt(url, withItemAt: temp)
        } else { try fileManager.moveItem(at: temp, to: url) }
    }

    private func export(_ db: UsageStore, to temp: URL, csv: Bool, range: UsageRange) throws {
        guard fileManager.createFile(atPath: temp.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let file = try FileHandle(forWritingTo: temp)
        defer { try? file.close() }
        func append(_ value: String) throws { try file.write(contentsOf: Data(value.utf8)) }
        try append(csv ? "timestamp_ms,source,provider,model,input,output,cache_read,cache_write,reported_input,billing_amount,billing_currency\r\n" : "[")
        let encoder = JSONEncoder()
        var first = true
        try db.visitEvents(from: range.from, until: range.until) { event in
            try autoreleasepool {
                if csv { try append(csvRow(event)) }
                else {
                    if !first { try append(",") }
                    try file.write(contentsOf: encoder.encode(event))
                    first = false
                }
            }
        }
        if !csv { try append("]\n") }
        try file.synchronize()
    }
}

private func csvRow(_ event: UsageEvent) -> String {
    let tokens = event.tokens
    func text(_ value: Int64?) -> String { value.map(String.init) ?? "" }
    let columns = [String(event.timestampMilliseconds), event.key.source, event.provider ?? "",
                   event.model ?? "", text(tokens.uncachedInput), text(tokens.output),
                   text(tokens.cacheRead), text(tokens.cacheWrite)]
    return columns.map(csvField).joined(separator: ",") + "\r\n"
}

private func csvField(_ value: String) -> String {
    let first = value.trimmingCharacters(in: .whitespacesAndNewlines).first
    let escaped = first.map { "=+-@".contains($0) } == true && Int64(value) == nil ? "'" + value : value
    return "\"" + escaped.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}

func milliseconds(_ value: Date) -> Int64 { Int64((value.timeIntervalSince1970 * 1000).rounded()) }
