import Foundation

public struct CostLine: Codable, Sendable {
    public let unit: BillingUnit
    public let quantity: Int64
    public let charge: Money
}

public struct CostEstimate: Codable, Sendable {
    public let tariff: ModelPrice?
    public let lines: [CostLine]
    public let knownSubtotal: Money?
    public let missing: [String]
    public let cacheSavings: Money?

    public let total: Money?

    init(tariff: ModelPrice?, lines: [CostLine], knownSubtotal: Money?, missing: [String], cacheSavings: Money?) {
        self.tariff = tariff
        self.lines = lines
        self.knownSubtotal = knownSubtotal
        self.missing = missing
        self.cacheSavings = cacheSavings
        total = missing.isEmpty ? knownSubtotal : nil
    }
}

public struct PriceCalculator {
    private let index: [String: [String: [ModelPrice]]]

    public init(catalog: PriceCatalog) {
        var entries: [String: [String: [ModelPrice]]] = [:]
        for price in catalog.prices {
            for id in Set(price.aliases + [price.model]) {
                entries[price.provider, default: [:]][id, default: []].append(price)
            }
        }
        index = entries.mapValues { $0.mapValues { $0.sorted { $0.effectiveAt > $1.effectiveAt } } }
    }

    public func estimate(_ event: UsageEvent, at pricingTime: Int64? = nil) -> CostEstimate {
        guard event.funding != .local else { return unavailable("local") }
        let time = pricingTime ?? event.timestampMilliseconds
        guard let model = event.model, let provider = event.provider,
              let price = index[provider]?[model]?.first(where: { $0.effectiveAt <= time }),
              var tier = price.tiers.first
        else { return unavailable("tariff") }
        let tokens = event.tokens
        var missing: [String] = []
        if price.tiers.count > 1 {
            if let context = tokens.requestInput, event.key.source == "codex" {
                tier = price.tiers.last(where: { $0.minimumInput <= context }) ?? tier
            } else if event.key.source == "codex" {
                // A cumulative-log delta can span multiple requests. Use the base
                // tier for a partial comparison without inferring the prompt size.
                missing.append("context")
            } else {
                guard let input = tokens.uncachedInput, let read = tokens.cacheRead,
                      let write = tokens.cacheWrite, let context = checkedSum([input, read, write])
                else { return unavailable("context", price: price) }
                tier = price.tiers.last(where: { $0.minimumInput <= context }) ?? tier
            }
        }
        var lines: [CostLine] = []

        func bill(_ unit: BillingUnit, _ count: Int64?, required: Bool = false) {
            guard let count, count >= 0 else {
                if required || tier[unit] != nil { missing.append(unit.rawValue) }
                return
            }
            guard count > 0 else { return }
            guard let rate = tier[unit] else {
                missing.append(unit.rawValue)
                return
            }
            lines.append(CostLine(unit: unit, quantity: count,
                                  charge: Money(rate.price(count), currency: price.currency)))
        }

        bill(.input, tokens.uncachedInput, required: true)
        bill(.output, tokens.output, required: true)
        bill(.cacheRead, tokens.cacheRead)
        if tier[.cacheWrite5m] != nil || tier[.cacheWrite1h] != nil {
            if tokens.cacheWrite != 0 {
                if let five = tokens.cacheWrite5m, let hour = tokens.cacheWrite1h,
                   checkedSum([five, hour]) == tokens.cacheWrite, tokens.cacheWrite != nil {
                    bill(.cacheWrite5m, five)
                    bill(.cacheWrite1h, hour)
                } else { missing.append(BillingUnit.cacheWrite.rawValue) }
            }
        } else { bill(.cacheWrite, tokens.cacheWrite) }
        bill(.webSearch, tokens.webSearch)
        bill(.webFetch, tokens.webFetch)

        let subtotal = lines.reduce(Decimal.zero) { $0 + $1.charge.amount.value }
        let cacheWrite = lines.filter { [.cacheWrite, .cacheWrite5m, .cacheWrite1h].contains($0.unit) }
            .reduce(Decimal.zero) { $0 + $1.charge.amount.value }
        let cacheSavings: Money?
        if let read = tokens.cacheRead, let write = tokens.cacheWrite,
           let count = checkedSum([read, write]), let base = tier[.input],
           !missing.contains(where: { $0.hasPrefix("cache") }) {
            let paidRead = read == 0 ? 0 : tier[.cacheRead]?.price(read) ?? 0
            cacheSavings = Money(base.price(count) - paidRead - cacheWrite, currency: price.currency)
        } else { cacheSavings = nil }
        return CostEstimate(tariff: price, lines: lines,
                            knownSubtotal: lines.isEmpty && !missing.isEmpty ? nil : Money(subtotal, currency: price.currency),
                            missing: missing, cacheSavings: cacheSavings)
    }

    private func unavailable(_ reason: String, price: ModelPrice? = nil) -> CostEstimate {
        CostEstimate(tariff: price, lines: [], knownSubtotal: nil, missing: [reason], cacheSavings: nil)
    }
}

private func checkedSum(_ values: [Int64]) -> Int64? {
    var sum: Int64 = 0
    for value in values {
        let result = sum.addingReportingOverflow(value)
        guard !result.overflow, value >= 0 else { return nil }
        sum = result.partialValue
    }
    return sum
}
