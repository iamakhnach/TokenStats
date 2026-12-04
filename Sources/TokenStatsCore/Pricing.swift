import Foundation

public struct DecimalValue: Codable, Equatable, Sendable {
    public let value: Decimal

    public init(_ value: Decimal) { self.value = value }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard raw.utf8.count <= 40,
              raw.range(of: #"^-?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid decimal string")
        }
        self.value = value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(NSDecimalNumber(decimal: value).stringValue)
    }
}

public struct Money: Codable, Equatable, Sendable {
    public let amount: DecimalValue
    public let currency: String

    public init(_ amount: Decimal, currency: String) {
        self.amount = DecimalValue(amount)
        self.currency = currency
    }
}

public struct UnitPrice: Codable, Equatable, Sendable {
    public let amount: DecimalValue
    public let units: Int64

    public init(_ amount: Decimal, per units: Int64 = 1_000_000) {
        self.amount = DecimalValue(amount)
        self.units = units
    }

    func price(_ count: Int64) -> Decimal {
        Decimal(count) * amount.value / Decimal(units)
    }
}

public enum BillingUnit: String, Codable, Hashable, CaseIterable, Sendable {
    case input, output, cacheRead, cacheWrite, cacheWrite5m, cacheWrite1h, webSearch, webFetch
}

public struct PriceTier: Codable, Equatable, Sendable {
    public let minimumInput: Int64
    public let rates: [String: UnitPrice]

    public init(minimumInput: Int64 = 0, rates: [BillingUnit: UnitPrice]) {
        self.minimumInput = minimumInput
        self.rates = Dictionary(uniqueKeysWithValues: rates.map { ($0.key.rawValue, $0.value) })
    }

    subscript(_ unit: BillingUnit) -> UnitPrice? { rates[unit.rawValue] }
}

public struct ModelPrice: Codable, Equatable, Sendable {
    public let provider: String
    public let model: String
    public let aliases: [String]
    public let currency: String
    public let effectiveAt: Int64
    public let verifiedAt: Int64
    public let source: String
    public let scope: String
    public let tiers: [PriceTier]

    public init(provider: String, model: String, aliases: [String], currency: String, effectiveAt: Int64,
                verifiedAt: Int64, source: String, scope: String, tiers: [PriceTier]) {
        self.provider = provider
        self.model = model
        self.aliases = aliases
        self.currency = currency
        self.effectiveAt = effectiveAt
        self.verifiedAt = verifiedAt
        self.source = source
        self.scope = scope
        self.tiers = tiers
    }
}

public struct PriceCatalog: Codable, Equatable, Sendable {
    public let format: Int
    public let prices: [ModelPrice]

    public init(format: Int = 1, prices: [ModelPrice]) {
        self.format = format
        self.prices = prices
    }

    struct Key: Hashable {
        let provider: String
        let model: String
        let date: Int64

        init(_ price: ModelPrice) {
            provider = price.provider
            model = price.model
            date = price.effectiveAt
        }
    }

    public static func read(_ data: Data) throws -> PriceCatalog {
        guard data.count <= 4 * 1024 * 1024 else { throw FinanceError.invalidCatalog }
        let catalog = try JSONDecoder().decode(Self.self, from: data)
        try catalog.validate()
        return catalog
    }

    public static func bundled() throws -> PriceCatalog {
        let embedded = Bundle.main.resourceURL
            .flatMap { Bundle(url: $0.appendingPathComponent("TokenStats_TokenStatsCore.bundle")) }
        guard let url = (embedded ?? Bundle.module).url(forResource: "prices", withExtension: "json") else {
            throw FinanceError.invalidCatalog
        }
        return try read(Data(contentsOf: url))
    }

    public func merging(_ other: PriceCatalog) throws -> PriceCatalog {
        try validate()
        try other.validate()
        var history = Dictionary(uniqueKeysWithValues: prices.map { (Key($0), $0) })
        for price in other.prices {
            let key = Key(price)
            if let existing = history[key], existing != price { throw FinanceError.conflictingPrice }
            history[key] = price
        }
        let merged = Self(format: format, prices: history.values.sorted {
            ($0.provider, $0.model, $0.effectiveAt) < ($1.provider, $1.model, $1.effectiveAt)
        })
        try merged.validate()
        return merged
    }

    func validate() throws {
        guard format == 1, prices.count <= 10_000 else { throw FinanceError.invalidCatalog }
        var keys = Set<Key>()
        var aliasOwners: [String: [String: String]] = [:]
        for price in prices {
            guard validCurrency(price.currency), !price.provider.isEmpty, !price.model.isEmpty,
                  !price.scope.isEmpty, price.effectiveAt >= 0, price.verifiedAt >= price.effectiveAt,
                  (price.source == "local" || secureCatalogURL(URL(string: price.source))),
                  keys.insert(Key(price)).inserted,
                  price.tiers.first?.minimumInput == 0,
                  zip(price.tiers, price.tiers.dropFirst()).allSatisfy({ $0.minimumInput < $1.minimumInput }),
                  price.tiers.allSatisfy({ tier in
                      tier[.input] != nil && tier[.output] != nil && tier.rates.allSatisfy { key, rate in
                          BillingUnit(rawValue: key) != nil && rate.units > 0 && validAmount(rate.amount.value)
                      }
                  }) else { throw FinanceError.invalidCatalog }
            for alias in price.aliases + [price.model] {
                guard !alias.isEmpty else { throw FinanceError.invalidCatalog }
                if let owner = aliasOwners[price.provider]?[alias], owner != price.model {
                    throw FinanceError.invalidCatalog
                }
                aliasOwners[price.provider, default: [:]][alias] = price.model
            }
        }
    }
}

public enum FinanceError: Error, Equatable {
    case invalidCatalog, conflictingPrice, invalidProfile, downloadRejected
}

func validCurrency(_ value: String) -> Bool {
    (3...8).contains(value.utf8.count) && value.utf8.allSatisfy { (65...90).contains($0) }
}

func validAmount(_ value: Decimal) -> Bool {
    !value.isNaN && value >= 0 && value <= Decimal(1_000_000_000_000)
}

func secureCatalogURL(_ url: URL?) -> Bool {
    guard let url else { return false }
    return url.scheme == "https" && url.host?.isEmpty == false && url.user == nil
        && url.password == nil && url.query == nil && url.fragment == nil
}
