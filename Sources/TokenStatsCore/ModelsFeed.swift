import Foundation

public enum ModelsFeed {
    public static let url = URL(string: "https://models.dev/api.json")!
    private static let providers = ["openai", "anthropic", "google", "deepseek", "alibaba", "mistral", "xai"]

    public static func refresh(history: PriceCatalog, time: Int64) async throws -> PriceCatalog {
        let data = try await CatalogFiles.downloadJSON(url, limit: 12 * 1024 * 1024)
        return try applying(data, to: history, time: time)
    }

    /// Imports standard textual API estimates. Official tariffs with billing details absent
    /// from the feed and manually entered prices retain precedence.
    public static func applying(_ data: Data, to history: PriceCatalog, time: Int64) throws -> PriceCatalog {
        guard data.count <= 12 * 1024 * 1024, time > 0 else { throw FinanceError.invalidCatalog }
        let feed = try JSONDecoder().decode(Feed.self, from: data)
        var versions: [ModelPrice] = []
        var usable = 0

        for (provider, models) in feed.models {
            for (id, model) in models {
                guard !id.isEmpty, id.utf8.count <= 160, model.status != "deprecated",
                      let tiers = model.cost?.priceTiers else { continue }
                usable += 1
                let latest = history.prices.filter { $0.provider == provider && ($0.model == id || $0.aliases.contains(id)) }
                    .max { $0.effectiveAt < $1.effectiveAt }
                if let latest {
                    if latest.source == "local" { continue }
                    // These published rates include cache lifetimes, scoped pricing or extra units.
                    if latest.source != url.absoluteString && (
                        latest.model == "claude-sonnet-4-6" || latest.model == "deepseek-flash" ||
                        latest.model == "qwen-flash" || latest.model == "gemini-3.5-flash-lite"
                    ) { continue }
                    if latest.source != url.absoluteString {
                        let incoming = Dictionary(uniqueKeysWithValues: tiers.map { ($0.minimumInput, $0) })
                        let coversPublishedTiers = latest.tiers.allSatisfy { published in
                            guard let replacement = incoming[published.minimumInput] else { return false }
                            return published.rates.keys.allSatisfy { replacement.rates[$0] != nil }
                        }
                        if !coversPublishedTiers { continue }
                    }
                    if latest.tiers == tiers || latest.effectiveAt >= time { continue }
                }
                versions.append(ModelPrice(
                    provider: provider, model: latest?.model ?? id, aliases: latest?.aliases ?? [],
                    currency: "USD", effectiveAt: time, verifiedAt: time, source: url.absoluteString,
                    scope: "Models.dev standard text API estimate. Provider terms and other modalities may differ.",
                    tiers: tiers
                ))
            }
        }
        guard usable > 0 else { throw FinanceError.invalidCatalog }
        var unique: [PriceCatalog.Key: ModelPrice] = [:]
        for version in versions.sorted(by: { ($0.provider, $0.model) < ($1.provider, $1.model) }) {
            let key = PriceCatalog.Key(version)
            if let prior = unique[key], prior != version { throw FinanceError.conflictingPrice }
            unique[key] = version
        }
        return try history.merging(PriceCatalog(format: 1, prices: Array(unique.values)))
    }

    private struct Key: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private struct Feed: Decodable {
        let models: [String: [String: Model]]

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Key.self)
            var found: [String: [String: Model]] = [:]
            for provider in providers {
                if let value = try root.decodeIfPresent(Provider.self, forKey: Key(stringValue: provider)) {
                    found[provider] = value.models
                }
            }
            models = found
        }
    }

    private struct Provider: Decodable { let models: [String: Model] }
    private struct Model: Decodable {
        let status: String?
        let cost: Cost?
    }

    private struct Cost: Decodable {
        struct Threshold: Decodable {
            let type: String
            let size: Int64?
        }

        let input: Decimal?
        let output: Decimal?
        let cache_read: Decimal?
        let cache_write: Decimal?
        let reasoning: Decimal?
        let tier: Threshold?
        let tiers: [Cost]?
        let context_over_200k: [String: Decimal]?

        func rates() -> [BillingUnit: UnitPrice]? {
            guard let input, let output, validAmount(input), validAmount(output),
                  reasoning.map({ $0 == output }) ?? true else { return nil }
            var rates: [BillingUnit: UnitPrice] = [.input: UnitPrice(input), .output: UnitPrice(output)]
            if let cache_read {
                guard validAmount(cache_read) else { return nil }
                rates[.cacheRead] = UnitPrice(cache_read)
            }
            if let cache_write {
                guard validAmount(cache_write) else { return nil }
                rates[.cacheWrite] = UnitPrice(cache_write)
            }
            return rates
        }

        var priceTiers: [PriceTier]? {
            guard let rates = rates() else { return nil }
            var result = [PriceTier(rates: rates)]
            if let tiers, !tiers.isEmpty {
                for cost in tiers {
                    guard cost.tier?.type == "context", let limit = cost.tier?.size,
                          limit > 0, limit < Int64.max, let prices = cost.rates()
                    else { return nil }
                    result.append(PriceTier(minimumInput: limit + 1, rates: prices))
                }
            } else if let other = context_over_200k {
                guard let input = other["input"], let output = other["output"],
                      validAmount(input), validAmount(output) else { return nil }
                var above: [BillingUnit: UnitPrice] = [.input: UnitPrice(input), .output: UnitPrice(output)]
                if let read = other["cache_read"], validAmount(read) { above[.cacheRead] = UnitPrice(read) }
                if let write = other["cache_write"], validAmount(write) { above[.cacheWrite] = UnitPrice(write) }
                result.append(PriceTier(minimumInput: 200_001, rates: above))
            }
            result.sort { $0.minimumInput < $1.minimumInput }
            guard Set(result.map(\.minimumInput)).count == result.count else { return nil }
            return result
        }
    }
}
