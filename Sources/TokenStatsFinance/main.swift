import Darwin
import Foundation
import TokenStatsCore

let help = """
Usage:
  tokenstats-finance catalog [HISTORY.json]
  tokenstats-finance merge HISTORY.json UPDATE.json
  tokenstats-finance refresh-models HISTORY.json
  tokenstats-finance refresh HISTORY.json HTTPS_URL
  tokenstats-finance refresh-if-due HISTORY.json HTTPS_URL
  tokenstats-finance estimate EVENT.json [HISTORY.json] [PRICE_TIME_MS]
  tokenstats-finance report DB.sqlite FROM_MS UNTIL_MS PROFILE.json|- HISTORY.json|- [PRICE_TIME_MS]

Estimates are comparisons against the selected API tariff. Confirmed API charges come from the profile.
Times are UTC Unix milliseconds. The upper time limit is exclusive.
"""

enum CommandError: Error { case arguments, missingDatabase }

func path(_ name: String) -> URL { URL(fileURLWithPath: name) }

func catalog(_ name: String?) throws -> PriceCatalog {
    let seed = try PriceCatalog.bundled()
    guard let name, name != "-", FileManager.default.fileExists(atPath: path(name).path) else { return seed }
    return try seed.merging(PriceCatalog.read(CatalogFiles.read(path(name))))
}

func emit<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try encoder.encode(value), as: UTF8.self))
}

func run() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    if args.isEmpty || args == ["--help"] { print(help); return }
    switch args[0] {
    case "catalog" where args.count <= 2:
        try emit(catalog(args.dropFirst().first))
    case "merge" where args.count == 3:
        let next = try catalog(args[1]).merging(PriceCatalog.read(CatalogFiles.read(path(args[2]))))
        try CatalogFiles.save(next, to: path(args[1]))
    case "refresh-models" where args.count == 2:
        let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        let updated = try await ModelsFeed.refresh(history: catalog(args[1]), time: now)
        try CatalogFiles.save(updated, to: path(args[1]))
    case "refresh" where args.count == 3, "refresh-if-due" where args.count == 3:
        if args[0] == "refresh-if-due",
           let modified = try? path(args[1]).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           Date().timeIntervalSince(modified) >= 0, Date().timeIntervalSince(modified) < 86_400 {
            return
        }
        guard let url = URL(string: args[2]) else { throw CommandError.arguments }
        let update = try await CatalogFiles.download(url)
        let next = try catalog(args[1]).merging(update)
        try CatalogFiles.save(next, to: path(args[1]))
    case "estimate" where (2...4).contains(args.count):
        let event = try JSONDecoder().decode(UsageEvent.self, from: CatalogFiles.read(path(args[1])))
        let time = args.count == 4 ? Int64(args[3]) : nil
        if args.count == 4 && time == nil { throw CommandError.arguments }
        let prices = try catalog(args.count >= 3 ? args[2] : nil)
        try emit(PriceCalculator(catalog: prices).estimate(event, at: time))
    case "report" where (6...7).contains(args.count):
        guard let from = Int64(args[2]), let until = Int64(args[3]) else { throw CommandError.arguments }
        let time = args.count == 7 ? Int64(args[6]) : nil
        if args.count == 7 && time == nil { throw CommandError.arguments }
        guard FileManager.default.fileExists(atPath: path(args[1]).path) else { throw CommandError.missingDatabase }
        let profile = try args[4] == "-" ? FinanceProfile.empty : FinanceProfile.read(CatalogFiles.read(path(args[4])))
        let calculator = try PriceCalculator(catalog: catalog(args[5]))
        try emit(FinanceReport.calculate(
            store: UsageStore(url: path(args[1])), calculator: calculator, profile: profile,
            from: from, until: until, currentPricesAt: time
        ))
    default: throw CommandError.arguments
    }
}

umask(0o077)
do { try await run() }
catch CommandError.arguments {
    fputs(help + "\n", stderr)
    exit(2)
} catch {
    let message: String
    switch error {
    case FinanceError.conflictingPrice: message = "A price version conflicts with the stored history."
    case FinanceError.invalidCatalog: message = "The price catalog is invalid."
    case FinanceError.invalidProfile: message = "The finance profile or time range is invalid."
    case FinanceError.downloadRejected: message = "The catalog endpoint or response was rejected."
    case CommandError.missingDatabase: message = "The TokenStats database does not exist."
    default: message = "The finance command failed."
    }
    fputs(message + "\n", stderr)
    exit(1)
}
