import Foundation

/// Reads a saved page from Cursor's v2 billing-items endpoint using its stable item IDs.
public struct CursorBillingImporter {
    private let store: UsageStore

    public init(store: UsageStore) { self.store = store }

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

    private struct Page: Decodable { let data: [Item] }

    private struct Item: Decodable {
        struct Display: Decodable { let model: String? }
        struct Pricing: Decodable { let currency: String; let contracted: String }
        let billingItemId: UUID
        let eventTime: String
        let product: String?
        let chargeCategory: String
        let usageType: String?
        let usage: [String: String]?
        let displayExtras: Display?
        let pricing: Pricing?
    }

    private func importFile(_ file: URL, report: inout ImportReport) throws {
        let source = "cursor"
        let stream = digest(Data(file.path.utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let date = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.stringValue ?? ""
        let generation = "\(inode):\(size):\(date)"
        let expected = try store.checkpoint(source: source, streamID: stream)
        guard generation != expected?.generation else { return }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let limit = 12 * 1024 * 1024
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw ImportFailure.snapshotTooLarge }
        let page = try JSONDecoder().decode(Page.self, from: bytes)
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let seconds = ISO8601DateFormatter()
        var updates: [UsageKey: UsageEvent] = [:]

        for item in page.data where item.product == "cursor" && item.chargeCategory == "usage" {
            func count(_ meter: String) -> Int64? {
                guard let raw = item.usage?[meter], let value = Int64(raw), value >= 0 else { return nil }
                return value
            }
            guard let date = fractional.date(from: item.eventTime) ?? seconds.date(from: item.eventTime),
                  let time = Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded()), time >= 0
            else { report.malformed += 1; continue }
            let input = count("prompt-text-tokens")
            let output = count("completion-text-tokens")
            let read = count("cached-prompt-text-tokens")
            let write = count("cache-write-text-tokens")
            let charge: Money?
            if let pricing = item.pricing, validCurrency(pricing.currency),
               pricing.contracted.range(of: #"^[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
               let amount = Decimal(string: pricing.contracted, locale: Locale(identifier: "en_US_POSIX")),
               validAmount(amount) {
                charge = Money(amount, currency: pricing.currency)
            } else { charge = nil }
            guard input != nil || output != nil || read != nil || write != nil || charge != nil else { continue }
            let id = item.billingItemId.uuidString.lowercased()
            let key = UsageKey(source: "cursor", sessionID: "billing-items", recordID: id)
            let funding: Funding
            switch item.usageType {
            case "included": funding = .subscription
            case "free": funding = .free
            default: funding = .unknown
            }
            let model = item.displayExtras?.model.flatMap { value in
                value.utf8.count <= 256 && !value.utf8.contains(0) ? value : nil
            }
            let row = UsageEvent(
                key: key, timestampMilliseconds: time, model: model, funding: funding, quality: .partial,
                tokens: TokenCounts(uncachedInput: input, cacheRead: read, cacheWrite: write, output: output),
                billingAmount: charge
            )
            if try (updates[key] ?? store.event(for: key)) != row { updates[key] = row }
        }

        // Stable item IDs make overlapping pages and duplicate file imports idempotent.
        try store.apply(Array(updates.values), source: source, streamID: stream, expected: expected,
                        next: ImportCheckpoint(generation: generation, position: Int64(bytes.count)))
        report.files += 1
        report.events += updates.count
    }
}
