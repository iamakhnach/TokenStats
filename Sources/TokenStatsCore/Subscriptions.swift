import Foundation

public struct ExchangeRate: Codable, Sendable {
    public let from: String
    public let to: String
    public let effectiveAt: Int64
    public let multiplier: DecimalValue

    public init(from: String, to: String, effectiveAt: Int64, multiplier: Decimal) {
        self.from = from
        self.to = to
        self.effectiveAt = effectiveAt
        self.multiplier = DecimalValue(multiplier)
    }
}

public struct SubscriptionPrice: Codable, Sendable {
    public let effectiveAt: Int64
    public let price: Money

    public init(effectiveAt: Int64, price: Money) {
        self.effectiveAt = effectiveAt
        self.price = price
    }
}

public struct BillingWindow: Codable, Equatable, Sendable {
    public let start: Int64
    public let end: Int64

    func contains(_ time: Int64) -> Bool { start <= time && time < end }
}

public struct Subscription: Codable, Sendable {
    public enum PeriodUnit: String, Codable, Sendable { case days, months, years }

    public let id: String
    public let service: String
    public let plan: String
    public let start: Int64
    public let end: Int64?
    public let timeZone: String
    public let periodUnit: PeriodUnit
    public let periodCount: Int
    public let sources: [String]
    /// User verifies that all otherwise-unclassified records from these sources belong to this plan.
    public let acceptUnknownFunding: Bool
    public let prices: [SubscriptionPrice]

    public init(id: String, service: String, plan: String, start: Int64, end: Int64? = nil,
                timeZone: String, periodUnit: PeriodUnit, periodCount: Int, sources: [String],
                acceptUnknownFunding: Bool, prices: [SubscriptionPrice]) {
        self.id = id
        self.service = service
        self.plan = plan
        self.start = start
        self.end = end
        self.timeZone = timeZone
        self.periodUnit = periodUnit
        self.periodCount = periodCount
        self.sources = sources
        self.acceptUnknownFunding = acceptUnknownFunding
        self.prices = prices
    }

    public func period(containing time: Int64) -> BillingWindow? {
        guard start >= 0, time >= start, time < 253_402_300_800_000,
              end.map({ time < $0 }) ?? true, let zone = TimeZone(identifier: timeZone),
              (1...3_660).contains(periodCount) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let anchor = Date(timeIntervalSince1970: Double(start) / 1000)
        let at = Date(timeIntervalSince1970: Double(time) / 1000)
        let unit: Calendar.Component
        switch periodUnit {
        case .days: unit = .day
        case .months: unit = .month
        case .years: unit = .year
        }

        func boundary(_ index: Int) -> Int64? {
            guard let date = calendar.date(byAdding: unit, value: index * periodCount, to: anchor) else { return nil }
            return Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded())
        }

        let distance = calendar.dateComponents([unit], from: anchor, to: at).value(for: unit) ?? 0
        var index = max(0, distance / periodCount)
        guard var lower = boundary(index) else { return nil }
        if lower > time, index > 0 {
            index -= 1
            guard let prior = boundary(index) else { return nil }
            lower = prior
        }
        guard var upper = boundary(index + 1) else { return nil }
        if upper <= time {
            lower = upper
            guard let following = boundary(index + 2) else { return nil }
            upper = following
        }
        let window = BillingWindow(start: lower, end: min(end ?? upper, upper))
        return window.contains(time) ? window : nil
    }
}

public struct ConfirmedAPICharge: Codable, Sendable {
    public let id: String
    public let timestamp: Int64
    public let amount: Money
}

public struct FinanceProfile: Codable, Sendable {
    public let format: Int
    public let currency: String
    public let rates: [ExchangeRate]
    public let subscriptions: [Subscription]
    public let confirmedAPICharges: [ConfirmedAPICharge]

    public init(format: Int = 1, currency: String, rates: [ExchangeRate],
                subscriptions: [Subscription], confirmedAPICharges: [ConfirmedAPICharge]) {
        self.format = format
        self.currency = currency
        self.rates = rates
        self.subscriptions = subscriptions
        self.confirmedAPICharges = confirmedAPICharges
    }

    public func validatedData() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static let empty = FinanceProfile(
        format: 1, currency: "USD", rates: [], subscriptions: [], confirmedAPICharges: []
    )

    public static func read(_ data: Data) throws -> FinanceProfile {
        guard data.count <= 4 * 1024 * 1024 else { throw FinanceError.invalidProfile }
        let profile = try JSONDecoder().decode(Self.self, from: data)
        try profile.validate()
        return profile
    }

    private func validate() throws {
        func validMoney(_ money: Money) -> Bool {
            validCurrency(money.currency) && validAmount(money.amount.value)
        }
        guard format == 1, validCurrency(currency),
              Set(subscriptions.map(\.id)).count == subscriptions.count,
              Set(confirmedAPICharges.map(\.id)).count == confirmedAPICharges.count,
              Set(rates.map { "\($0.from):\($0.to):\($0.effectiveAt)" }).count == rates.count,
              subscriptions.allSatisfy({ plan in
                  !plan.id.isEmpty && !plan.service.isEmpty && !plan.plan.isEmpty && !plan.sources.isEmpty
                      && (1...3_660).contains(plan.periodCount) && TimeZone(identifier: plan.timeZone) != nil
                      && (0..<253_402_300_800_000).contains(plan.start)
                      && (plan.end.map { $0 > plan.start && $0 < 253_402_300_800_000 } ?? true)
                      && !plan.prices.isEmpty && plan.prices.contains { $0.effectiveAt <= plan.start }
                      && Set(plan.prices.map(\.effectiveAt)).count == plan.prices.count
                      && plan.prices.allSatisfy { $0.effectiveAt >= 0 && validMoney($0.price) }
              }),
              rates.allSatisfy({
                  validCurrency($0.from) && validCurrency($0.to) && $0.from != $0.to && $0.effectiveAt >= 0
                      && validAmount($0.multiplier.value) && $0.multiplier.value > 0
              }),
              confirmedAPICharges.allSatisfy({ !$0.id.isEmpty && $0.timestamp >= 0 && validMoney($0.amount) })
        else { throw FinanceError.invalidProfile }
    }

    func converted(_ money: Money, at time: Int64) -> Decimal? {
        if money.currency == currency { return money.amount.value }
        let rate = rates.filter { $0.from == money.currency && $0.to == currency && $0.effectiveAt <= time }
            .max { $0.effectiveAt < $1.effectiveAt }
        return rate.map { money.amount.value * $0.multiplier.value }
    }
}
