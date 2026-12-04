import Foundation

public struct CostSummary: Codable, Sendable {
    public private(set) var events = 0
    public private(set) var missing = 0
    public private(set) var partiallyEstimated: Int?
    public private(set) var partialEvidence = 0
    public private(set) var knownSubtotal: Money?
    public private(set) var knownCacheSavings: Money?

    fileprivate mutating func add(_ contribution: Contribution, in currency: String) {
        events += 1
        if contribution.partial { partialEvidence += 1 }
        if contribution.missing {
            missing += 1
            if contribution.subtotal != nil { partiallyEstimated = (partiallyEstimated ?? 0) + 1 }
        }
        if let subtotal = contribution.subtotal {
            knownSubtotal = Money((knownSubtotal?.amount.value ?? 0) + subtotal, currency: currency)
        }
        if let savings = contribution.cacheSavings {
            knownCacheSavings = Money((knownCacheSavings?.amount.value ?? 0) + savings, currency: currency)
        }
    }
}

private struct Contribution {
    let subtotal: Decimal?
    let cacheSavings: Decimal?
    let missing: Bool
    let partial: Bool

    init(_ estimate: CostEstimate, event: UsageEvent, profile: FinanceProfile) {
        let time = event.timestampMilliseconds
        subtotal = estimate.knownSubtotal.flatMap { profile.converted($0, at: time) }
        cacheSavings = estimate.cacheSavings.flatMap { profile.converted($0, at: time) }
        missing = event.funding != .local && (estimate.total == nil || subtotal == nil)
        partial = event.quality != .exact
    }
}

public struct SubscriptionSummary: Codable, Sendable {
    public let id: String
    public let service: String
    public let plan: String
    public let window: BillingWindow
    public let nextPayment: Int64?
    public let estimatedFee: Money?
    public let equivalent: CostSummary
    public let ambiguousEvents: Int
    public let breakEvenEquivalent: Money?
    public let difference: Money?
    public let coverageRatio: DecimalValue?
    public let projectedEquivalent: Money?
}

public struct BillingSummary: Codable, Sendable {
    public private(set) var events = 0
    public private(set) var missingRates = 0
    public private(set) var knownSubtotal: Money?

    fileprivate mutating func add(_ charge: Money?, at time: Int64, profile: FinanceProfile) {
        events += 1
        guard let charge, let converted = profile.converted(charge, at: time) else {
            missingRates += 1
            return
        }
        knownSubtotal = Money((knownSubtotal?.amount.value ?? 0) + converted, currency: profile.currency)
    }
}

public struct ServiceComparison: Codable, Sendable {
    public let service: String
    public let sources: [String]
    public let payments: BillingSummary
    public let apiEstimate: Money?
    public let events: Int
    public let incompleteEvents: Int
    public let hasSharedSources: Bool
    public let difference: Money?
    public let ratio: DecimalValue?
}

public struct FinanceReport: Codable, Sendable {
    public let currency: String
    public let window: BillingWindow
    public let subscription: CostSummary
    public let apiUsageEstimate: CostSummary
    public let unknownFunding: CostSummary
    public let free: CostSummary
    public let localUsage: CostSummary?
    public let confirmedAPIKnownSubtotal: Money?
    public let confirmedAPIMissingRates: Int
    public let importedBillingBySource: [String: BillingSummary]
    public let attributedToMultiplePlans: Int
    public let subscriptionPayments: BillingSummary?
    public let serviceComparisons: [ServiceComparison]?
    public var apiEstimateKnownSubtotal: Money? {
        let amounts = bySource.values.compactMap { $0.knownSubtotal?.amount.value }
        return amounts.isEmpty ? nil : Money(amounts.reduce(0, +), currency: currency)
    }
    public var apiEstimateMissingEvents: Int { bySource.values.reduce(0) { $0 + $1.missing } }
    public var apiEstimatePartialEvents: Int { bySource.values.reduce(0) { $0 + ($1.partiallyEstimated ?? 0) } }
    public let activeSubscriptionKnownSubtotal: Money?
    public let activeSubscriptionsMissingRates: Int
    public let activeSubscriptions: [SubscriptionSummary]
    public let bySource: [String: CostSummary]
    public let byProvider: [String: CostSummary]
    public let byModel: [String: CostSummary]
    public let byProject: [String: CostSummary]
    public let byUTCDay: [String: CostSummary]
    public let sessionCount: Int
    public let averageEquivalentPerEvent: Money?
    public let averageEquivalentPerSession: Money?
    public let averageEquivalentPerDay: Money?

    public static func calculate(
        store: UsageStore, calculator: PriceCalculator, profile: FinanceProfile,
        from: Int64, until: Int64, currentPricesAt: Int64? = nil
    ) throws -> FinanceReport {
        guard from >= 0, until > from, until <= 253_402_300_800_000 else { throw FinanceError.invalidProfile }
        let asOf = until - 1
        let active = profile.subscriptions.compactMap { plan in
            plan.period(containing: asOf).map { (plan, $0) }
        }
        var servicesBySource: [String: Set<String>] = [:]
        var sourcesByService: [String: Set<String>] = [:]
        for plan in profile.subscriptions where plan.start < until && (plan.end ?? until) > from {
            for source in plan.sources {
                servicesBySource[source, default: []].insert(plan.service)
                sourcesByService[plan.service, default: []].insert(source)
            }
        }
        var comparisonUsage: [String: CostSummary] = [:]
        let readFrom = min(from, active.map { $0.1.start }.min() ?? from)
        var buckets: [Funding: CostSummary] = [:]
        var importedBilling: [String: BillingSummary] = [:]
        var bySource: [String: CostSummary] = [:]
        var byProvider: [String: CostSummary] = [:]
        var byModel: [String: CostSummary] = [:]
        var byProject: [String: CostSummary] = [:]
        var byDay: [String: CostSummary] = [:]
        var bySubscription: [String: CostSummary] = [:]
        var shared = 0
        var ambiguousBySubscription: [String: Int] = [:]
        var sessions: [String: Set<String>] = [:]
        var all = CostSummary()
        let dayFormat = ISO8601DateFormatter()
        dayFormat.formatOptions = [.withFullDate]
        dayFormat.timeZone = TimeZone(secondsFromGMT: 0)
        var lastDayIndex: Int64 = -1
        var lastDay = ""

        try store.visitEvents(from: readFrom, until: until) { event in
            let time = event.timestampMilliseconds
            let estimate = calculator.estimate(event, at: currentPricesAt)
            let contribution = Contribution(estimate, event: event, profile: profile)
            let plans = profile.subscriptions.filter {
                $0.sources.contains(event.key.source) && time >= $0.start
                    && ($0.end.map { time < $0 } ?? true)
                    && (event.funding == .subscription || (event.funding == .unknown && $0.acceptUnknownFunding))
            }
            if plans.count == 1, let plan = plans.first,
               active.contains(where: { $0.0.id == plan.id && $0.1.contains(time) }) {
                bySubscription[plan.id, default: CostSummary()].add(contribution, in: profile.currency)
            }
            if plans.count > 1 {
                for (plan, window) in active where window.contains(time) && plans.contains(where: { $0.id == plan.id }) {
                    ambiguousBySubscription[plan.id, default: 0] += 1
                }
            }
            guard time >= from else { return }
            if let billing = event.billingAmount {
                importedBilling[event.key.source, default: BillingSummary()].add(billing, at: time, profile: profile)
            }
            if plans.count > 1 { shared += 1 }
            let funding: Funding = plans.count == 1 ? .subscription : event.funding
            buckets[funding, default: CostSummary()].add(contribution, in: profile.currency)
            bySource[event.key.source, default: CostSummary()].add(contribution, in: profile.currency)
            if event.funding == .subscription || event.funding == .unknown,
               let owners = servicesBySource[event.key.source], owners.count == 1, let service = owners.first {
                comparisonUsage[service, default: CostSummary()].add(contribution, in: profile.currency)
            }
            byProvider[event.provider ?? "", default: CostSummary()].add(contribution, in: profile.currency)
            let modelKey = [event.provider, event.model].compactMap { $0 }.joined(separator: "/")
            byModel[modelKey, default: CostSummary()].add(contribution, in: profile.currency)
            byProject[event.project ?? "", default: CostSummary()].add(contribution, in: profile.currency)
            let dayIndex = time / 86_400_000
            if lastDayIndex != dayIndex {
                lastDayIndex = dayIndex
                lastDay = dayFormat.string(from: Date(timeIntervalSince1970: Double(time) / 1000))
            }
            byDay[lastDay, default: CostSummary()].add(contribution, in: profile.currency)
            if funding != .local {
                sessions[event.key.source, default: []].insert(event.key.sessionID)
                all.add(contribution, in: profile.currency)
            }
        }

        let charges = profile.confirmedAPICharges.filter { from <= $0.timestamp && $0.timestamp < until }
        let converted = charges.compactMap { profile.converted($0.amount, at: $0.timestamp) }

        var payments = BillingSummary()
        var paymentsByService: [String: BillingSummary] = [:]
        for plan in profile.subscriptions {
            var time = max(from, plan.start)
            let prices = plan.prices.sorted { $0.effectiveAt < $1.effectiveAt }
            var priceIndex = 0
            var price: Money?
            while time < until, let window = plan.period(containing: time) {
                if window.start >= from {
                    while priceIndex < prices.count, prices[priceIndex].effectiveAt <= window.start {
                        price = prices[priceIndex].price
                        priceIndex += 1
                    }
                    payments.add(price, at: window.start, profile: profile)
                    paymentsByService[plan.service, default: BillingSummary()].add(price, at: window.start, profile: profile)
                }
                time = window.end
            }
        }

        let comparisons = sourcesByService.map { service, sources in
            let paid = paymentsByService[service] ?? BillingSummary()
            let usage = comparisonUsage[service] ?? CostSummary()
            let shared = sources.contains { (servicesBySource[$0]?.count ?? 0) > 1 }
            let api = usage.knownSubtotal
            let fee = paid.missingRates == 0 ? paid.knownSubtotal?.amount.value : nil
            let comparable = !shared ? api?.amount.value : nil
            let difference = comparable.flatMap { value in fee.map { Money(value - $0, currency: profile.currency) } }
            let ratio = comparable.flatMap { value in fee.flatMap { $0 > 0 ? DecimalValue(value / $0) : nil } }
            return ServiceComparison(service: service, sources: sources.sorted(), payments: paid,
                                     apiEstimate: api, events: usage.events, incompleteEvents: usage.missing,
                                     hasSharedSources: shared, difference: difference, ratio: ratio)
        }.sorted {
            if $0.ratio?.value != $1.ratio?.value {
                return ($0.ratio?.value ?? -1) > ($1.ratio?.value ?? -1)
            }
            return $0.service < $1.service
        }

        let subscriptions = active.map { plan, window in
            let fee = plan.prices.filter { $0.effectiveAt <= window.start }
                .max { $0.effectiveAt < $1.effectiveAt }
                .flatMap { profile.converted($0.price, at: window.start) }
            let totals = bySubscription[plan.id] ?? CostSummary()
            let ambiguous = ambiguousBySubscription[plan.id] ?? 0
            let equivalent = totals.missing == 0 && ambiguous == 0 ? totals.knownSubtotal?.amount.value : nil
            let difference = equivalent.flatMap { value in fee.map { value - $0 } }
            let ratio = equivalent.flatMap { value in fee.flatMap { $0 > 0 ? DecimalValue(value / $0) : nil } }
            let elapsed = until - window.start
            let forecast = equivalent.flatMap { value in
                elapsed > 0 ? value * Decimal(window.end - window.start) / Decimal(elapsed) : nil
            }
            return SubscriptionSummary(
                id: plan.id, service: plan.service, plan: plan.plan, window: window,
                nextPayment: plan.end.map({ $0 <= window.end }) == true ? nil : window.end,
                estimatedFee: fee.map { Money($0, currency: profile.currency) }, equivalent: totals, ambiguousEvents: ambiguous,
                breakEvenEquivalent: fee.map { Money($0, currency: profile.currency) },
                difference: difference.map { Money($0, currency: profile.currency) }, coverageRatio: ratio,
                projectedEquivalent: forecast.map { Money($0, currency: profile.currency) }
            )
        }

        let fees = subscriptions.compactMap { $0.estimatedFee?.amount.value }
        let sessionCount = sessions.values.reduce(0) { $0 + $1.count }
        func average(divisor: Decimal) -> Money? {
            guard divisor > 0, all.missing == 0, let amount = all.knownSubtotal?.amount.value else { return nil }
            return Money(amount / divisor, currency: profile.currency)
        }

        return FinanceReport(
            currency: profile.currency, window: BillingWindow(start: from, end: until),
            subscription: buckets[.subscription] ?? CostSummary(), apiUsageEstimate: buckets[.api] ?? CostSummary(),
            unknownFunding: buckets[.unknown] ?? CostSummary(), free: buckets[.free] ?? CostSummary(),
            localUsage: buckets[.local],
            confirmedAPIKnownSubtotal: converted.isEmpty ? nil : Money(converted.reduce(0, +), currency: profile.currency),
            confirmedAPIMissingRates: charges.count - converted.count, importedBillingBySource: importedBilling,
            attributedToMultiplePlans: shared,
            subscriptionPayments: payments, serviceComparisons: comparisons,
            activeSubscriptionKnownSubtotal: fees.isEmpty ? nil : Money(fees.reduce(0, +), currency: profile.currency),
            activeSubscriptionsMissingRates: subscriptions.count - fees.count, activeSubscriptions: subscriptions,
            bySource: bySource, byProvider: byProvider, byModel: byModel, byProject: byProject, byUTCDay: byDay,
            sessionCount: sessionCount, averageEquivalentPerEvent: average(divisor: Decimal(all.events)),
            averageEquivalentPerSession: average(divisor: Decimal(sessionCount)),
            averageEquivalentPerDay: average(divisor: Decimal(until - from) / 86_400_000)
        )
    }
}
