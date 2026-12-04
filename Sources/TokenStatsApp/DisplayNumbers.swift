import Foundation
import TokenStatsCore

private func displayFormatter(_ style: NumberFormatter.Style, fractionDigits: ClosedRange<Int>) -> NumberFormatter {
    let formatter = NumberFormatter()
    formatter.locale = Locale(identifier: "ru_RU")
    formatter.numberStyle = style
    formatter.usesGroupingSeparator = true
    formatter.groupingSeparator = "\u{202F}"
    formatter.decimalSeparator = ","
    formatter.minimumFractionDigits = fractionDigits.lowerBound
    formatter.maximumFractionDigits = fractionDigits.upperBound
    return formatter
}

private let integerFormatter = displayFormatter(.decimal, fractionDigits: 0...0)
private let moneyFormatter = displayFormatter(.decimal, fractionDigits: 2...5)
private let preciseMoneyFormatter = displayFormatter(.decimal, fractionDigits: 2...12)
private let percentageFormatter = displayFormatter(.percent, fractionDigits: 0...1)

func number(_ value: Int64?) -> String {
    value.flatMap { integerFormatter.string(from: NSNumber(value: $0)) } ?? "—"
}

func money(_ value: Money?, precise: Bool = false) -> String {
    guard let value else { return "—" }
    let formatter = precise ? preciseMoneyFormatter : moneyFormatter
    guard let amount = formatter.string(from: NSDecimalNumber(decimal: value.amount.value)) else { return "—" }
    return amount + " " + value.currency
}

func percentage(_ value: Decimal?) -> String {
    value.flatMap { percentageFormatter.string(from: NSDecimalNumber(decimal: $0)) } ?? "—"
}

func decimalInput(_ value: Decimal) -> String {
    NSDecimalNumber(decimal: value).stringValue.replacingOccurrences(of: ".", with: ",")
}
