import AppKit
import TokenStatsCore

final class FinanceEditors {
    typealias Translate = (String, String) -> String
    private let model: AppModel
    private let tr: Translate
    private let window: NSWindow
    private let changed: () -> Void

    init(model: AppModel, window: NSWindow, translate: @escaping Translate, changed: @escaping () -> Void) {
        self.model = model
        self.window = window
        self.tr = translate
        self.changed = changed
    }

    private func form(_ title: String, _ fields: [(String, NSView)], submit: @escaping () -> Bool) {
        let grid = NSGridView(views: fields.map { label, control in
            [NSTextField(labelWithString: label), control]
        })
        grid.rowSpacing = 9
        grid.columnSpacing = 12
        if !fields.isEmpty {
            grid.column(at: 0).xPlacement = .trailing
            grid.column(at: 1).xPlacement = .fill
        }
        let alert = NSAlert()
        alert.messageText = title
        grid.frame.size = grid.fittingSize
        alert.accessoryView = grid
        alert.addButton(withTitle: tr("Сохранить", "Save"))
        alert.addButton(withTitle: tr("Отмена", "Cancel"))
        func ask() {
            alert.beginSheetModal(for: window) { answer in
                guard answer == .alertFirstButtonReturn else { return }
                if !submit() {
                    alert.informativeText = self.tr("Проверьте обязательные поля, дату и суммы.",
                                                    "Check required fields, the date and the amounts.")
                    DispatchQueue.main.async { ask() }
                }
            }
        }
        ask()
    }

    private func field(_ value: String = "") -> NSTextField {
        let item = NSTextField(string: value)
        item.widthAnchor.constraint(greaterThanOrEqualToConstant: 205).isActive = true
        return item
    }

    private func picker(_ initial: Date) -> NSDatePicker {
        let control = NSDatePicker()
        control.datePickerElements = [.yearMonthDay, .hourMinuteSecond]
        control.dateValue = initial
        return control
    }

    private func text(_ input: NSTextField) -> String {
        input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func decimal(_ input: NSTextField) -> Decimal? {
        let value = text(input).replacingOccurrences(of: ",", with: ".")
        guard value.range(of: #"^[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
              value.count <= 30, let result = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              !result.isNaN, result <= 1_000_000_000_000 else { return nil }
        return result
    }

    private func saved(_ ok: Bool) {
        if ok { changed(); return }
        let alert = NSAlert()
        alert.messageText = tr("Изменения не сохранены", "Changes were not saved")
        alert.informativeText = tr("Проверьте код валюты, даты и наличие версии на эту дату.",
                                    "Check the currency code, dates and whether a version already exists for that timestamp.")
        alert.beginSheetModal(for: window)
    }

    func subscription(_ existing: Subscription? = nil, currency: String) {
        let service = field(existing?.service ?? "")
        let name = field(existing?.plan ?? "")
        let billing = NSPopUpButton()
        billing.addItems(withTitles: [tr("Дни", "Days"), tr("Месяцы", "Months"), tr("Годы", "Years")])
        let units: [Subscription.PeriodUnit] = [.days, .months, .years]
        billing.selectItem(at: existing.flatMap { units.firstIndex(of: $0.periodUnit) } ?? 1)
        let count = field(String(existing?.periodCount ?? 1))
        let codes = field(existing?.sources.joined(separator: ", ") ?? "codex")
        let current = existing?.prices.max { $0.effectiveAt < $1.effectiveAt }
        let cost = field(current.map { NSDecimalNumber(decimal: $0.price.amount.value).stringValue } ?? "")
        let denomination = field(current?.price.currency ?? currency)
        let date = picker(existing.map { Date(timeIntervalSince1970: Double($0.start) / 1000) } ?? Date())
        date.isEnabled = existing == nil
        let dateOfPrice = picker(Date())
        let unclassified = NSButton(checkboxWithTitle: tr("Привязывать неразмеченные записи",
                                                           "Attribute unclassified events"), target: nil, action: nil)
        unclassified.state = existing?.acceptUnknownFunding == true ? .on : .off
        var fields: [(String, NSView)] = [
            (tr("Сервис", "Service"), service), (tr("План", "Plan"), name),
            (tr("Начало", "Start"), date), (tr("Единица периода", "Period unit"), billing),
            (tr("Длительность", "Period length"), count),
            (tr("Источники через запятую", "Comma-separated sources"), codes),
            (tr("Цена периода", "Period fee"), cost), (tr("Валюта", "Currency"), denomination)
        ]
        if existing != nil { fields.append((tr("Цена действует с", "Price effective from"), dateOfPrice)) }
        fields.append(("", unclassified))
        form(existing == nil ? tr("Новая подписка", "New subscription") : tr("Изменить подписку", "Edit subscription"),
             fields) { [self] in
            let toolIDs = Array(Set(text(codes).components(separatedBy: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }.filter { !$0.isEmpty })).sorted()
            guard !text(service).isEmpty, !text(name).isEmpty, !toolIDs.isEmpty,
                  let interval = Int(text(count)), (1...3_660).contains(interval),
                  let amount = decimal(cost), units.indices.contains(billing.indexOfSelectedItem)
            else { return false }
            let start = existing?.start ?? milliseconds(date.dateValue)
            let fee = Money(amount, currency: text(denomination).uppercased())
            let priceStart = existing == nil ? start : milliseconds(dateOfPrice.dateValue)
            guard existing == nil || priceStart >= start else { return false }
            var prices = existing?.prices ?? []
            if current?.price != fee || existing == nil {
                prices.removeAll { $0.effectiveAt == priceStart }
                prices.append(SubscriptionPrice(effectiveAt: priceStart, price: fee))
            }
            let plan = Subscription(id: existing?.id ?? UUID().uuidString, service: text(service), plan: text(name),
                                    start: start, end: existing?.end, timeZone: existing?.timeZone ?? TimeZone.current.identifier,
                                    periodUnit: units[billing.indexOfSelectedItem], periodCount: interval,
                                    sources: toolIDs, acceptUnknownFunding: unclassified.state == .on, prices: prices)
            model.updateProfile({ profile in
                var plans = profile.subscriptions
                if let index = plans.firstIndex(where: { $0.id == plan.id }) { plans[index] = plan }
                else { plans.append(plan) }
                return FinanceProfile(currency: profile.currency, rates: profile.rates, subscriptions: plans,
                                      confirmedAPICharges: profile.confirmedAPICharges)
            }, completion: saved)
            return true
        }
    }

    func stop(_ existing: Subscription) {
        let date = picker(Date())
        form(tr("Дата прекращения подписки", "Subscription end date"), [(tr("Окончание", "End"), date)]) { [self] in
            let end = milliseconds(date.dateValue)
            guard end > existing.start else { return false }
            let change = Subscription(id: existing.id, service: existing.service, plan: existing.plan,
                                      start: existing.start, end: end, timeZone: existing.timeZone,
                                      periodUnit: existing.periodUnit, periodCount: existing.periodCount,
                                      sources: existing.sources, acceptUnknownFunding: existing.acceptUnknownFunding,
                                      prices: existing.prices)
            model.updateProfile({ profile in
                FinanceProfile(currency: profile.currency, rates: profile.rates,
                               subscriptions: profile.subscriptions.map { $0.id == change.id ? change : $0 },
                               confirmedAPICharges: profile.confirmedAPICharges)
            }, completion: saved)
            return true
        }
    }

    func exchange() {
        let from = field("USD")
        let to = field("EUR")
        let rate = field()
        let date = picker(Date())
        form(tr("Добавить курс", "Add exchange rate"), [
            (tr("Из валюты", "From currency"), from), (tr("В валюту", "To currency"), to),
            (tr("Множитель", "Multiplier"), rate), (tr("Действует с", "Effective from"), date)
        ]) { [self] in
            guard let multiplier = decimal(rate), multiplier > 0 else { return false }
            let entry = ExchangeRate(from: text(from).uppercased(), to: text(to).uppercased(),
                                     effectiveAt: milliseconds(date.dateValue), multiplier: multiplier)
            model.updateProfile({ profile in
                var rates = profile.rates.filter {
                    $0.from != entry.from || $0.to != entry.to || $0.effectiveAt != entry.effectiveAt
                }
                rates.append(entry)
                return FinanceProfile(currency: profile.currency, rates: rates, subscriptions: profile.subscriptions,
                                      confirmedAPICharges: profile.confirmedAPICharges)
            }, completion: saved)
            return true
        }
    }

    func reportingCurrency(_ current: String) {
        let code = field(current)
        form(tr("Валюта отчёта", "Reporting currency"), [(tr("Код валюты", "Currency code"), code)]) { [self] in
            let value = text(code).uppercased()
            guard value.count >= 3 else { return false }
            model.updateProfile({ profile in
                FinanceProfile(currency: value, rates: profile.rates, subscriptions: profile.subscriptions,
                               confirmedAPICharges: profile.confirmedAPICharges)
            }, completion: saved)
            return true
        }
    }

    func calculator(_ prices: [ModelPrice], engine: PriceCalculator) {
        let keys = Array(Set(prices.map { $0.provider + "/" + $0.model })).sorted()
        let models = NSComboBox()
        models.addItems(withObjectValues: keys)
        models.completes = true
        models.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        models.stringValue = keys.first ?? ""
        let at = picker(Date())
        let labels = [
            tr("Вход без кэша", "Uncached input"), tr("Выход с рассуждениями", "Output including reasoning"),
            tr("Чтение кэша", "Cache read"), tr("Запись кэша без TTL", "Cache write without TTL"),
            tr("Запись кэша на 5 минут", "Cache write for 5 minutes"), tr("Запись кэша на час", "Cache write for 1 hour"),
            tr("Веб-поиск", "Web searches"), tr("Загрузка веб-страниц", "Web fetches")
        ]
        let counts = labels.map { _ in field("0") }
        var controls: [(String, NSView)] = [(tr("Провайдер / модель", "Provider / model"), models),
                                           (tr("Дата тарифа", "Tariff date"), at)]
        controls += zip(labels, counts).map { ($0.0, $0.1) }
        form(tr("Калькулятор тарифа API", "API tariff calculator"), controls) { [self] in
            let name = models.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", maxSplits: 1)
            let values = counts.compactMap { Int64(text($0)) }
            guard name.count == 2, values.count == 8,
                  values.allSatisfy({ (0...1_000_000_000_000).contains($0) }),
                  values[3] == 0 || (values[4] == 0 && values[5] == 0) else { return false }
            let time = milliseconds(at.dateValue)
            let event = UsageEvent(key: UsageKey(source: "calculator", sessionID: "preview", recordID: "estimate"),
                                   timestampMilliseconds: time, provider: String(name[0]), model: String(name[1]),
                                   quality: .estimated,
                                   tokens: TokenCounts(uncachedInput: values[0], cacheRead: values[2],
                                       cacheWrite: values[3] + values[4] + values[5], output: values[1],
                                       cacheWrite5m: values[3] == 0 ? values[4] : nil,
                                       cacheWrite1h: values[3] == 0 ? values[5] : nil,
                                       webSearch: values[6], webFetch: values[7]))
            let estimate = engine.estimate(event)
            let names: [BillingUnit: String] = [.input: labels[0], .output: labels[1], .cacheRead: labels[2],
                .cacheWrite: labels[3], .cacheWrite5m: labels[4], .cacheWrite1h: labels[5],
                .webSearch: labels[6], .webFetch: labels[7]]
            func precise(_ amount: Money) -> String {
                amount.amount.value.formatted(.number.precision(.fractionLength(2...12))) + " " + amount.currency
            }
            var lines = estimate.lines.map { (names[$0.unit] ?? $0.unit.rawValue) + " · " + precise($0.charge) }
            if !estimate.missing.isEmpty {
                lines.append(tr("Неполный расчёт: ", "Incomplete estimate: ") + estimate.missing.joined(separator: ", "))
            }
            if let savings = estimate.cacheSavings {
                lines.append(tr("Разница из-за кэша: ", "Cache savings or surcharge: ") + precise(savings))
            }
            DispatchQueue.main.async {
                let result = NSAlert()
                result.messageText = estimate.total.map { self.tr("Итого: ", "Total: ") + precise($0) }
                    ?? self.tr("Доступная часть: ", "Known subtotal: ") + (estimate.knownSubtotal.map(precise) ?? "—")
                result.informativeText = lines.joined(separator: "\n")
                result.beginSheetModal(for: self.window)
            }
            return true
        }
    }

    func tariff(_ existing: ModelPrice? = nil) {
        let provider = field(existing?.provider ?? "")
        let name = field(existing?.model ?? "")
        let aliases = field(existing?.aliases.joined(separator: ", ") ?? "")
        let currency = field(existing?.currency ?? "USD")
        let date = picker(Date())
        let units: [(BillingUnit, String)] = [
            (.input, tr("Вход / 1 млн", "Input / 1M")), (.output, tr("Выход / 1 млн", "Output / 1M")),
            (.cacheRead, tr("Чтение кэша / 1 млн", "Cache read / 1M")),
            (.cacheWrite, tr("Запись кэша / 1 млн", "Cache write / 1M")),
            (.cacheWrite5m, tr("Запись 5 мин / 1 млн", "Cache write 5 min / 1M")),
            (.cacheWrite1h, tr("Запись 1 ч / 1 млн", "Cache write 1 h / 1M"))
        ]
        let controls = units.map { key, title -> (BillingUnit, String, NSTextField) in
            let value = existing?.tiers.first?.rates[key.rawValue].map {
                NSDecimalNumber(decimal: $0.amount.value * 1_000_000 / Decimal($0.units)).stringValue
            } ?? ""
            return (key, title, field(value))
        }
        if existing != nil { provider.isEnabled = false; name.isEnabled = false }
        let fields: [(String, NSView)] = [(tr("Провайдер", "Provider"), provider), (tr("Модель", "Model"), name),
                                         (tr("Алиасы", "Aliases"), aliases), (tr("Валюта", "Currency"), currency),
                                         (tr("Действует с", "Effective from"), date)] + controls.map { ($0.1, $0.2) }
        form(tr("Новая версия тарифа", "New tariff version"), fields) { [self] in
            guard !text(provider).isEmpty, !text(name).isEmpty else { return false }
            var rates: [BillingUnit: UnitPrice] = [:]
            for (unit, _, control) in controls where !text(control).isEmpty {
                guard let amount = decimal(control) else { return false }
                rates[unit] = UnitPrice(amount)
            }
            guard rates[.input] != nil, rates[.output] != nil,
                  rates[.cacheWrite] == nil || (rates[.cacheWrite5m] == nil && rates[.cacheWrite1h] == nil)
            else { return false }
            // Preserve paid web tools and existing context tiers when revising a published base rate.
            for key in [BillingUnit.webSearch, .webFetch] {
                rates[key] = existing?.tiers.first?.rates[key.rawValue]
            }
            let tiers = [PriceTier(rates: rates)] + Array(existing?.tiers.dropFirst() ?? [])
            let effective = milliseconds(date.dateValue)
            let version = ModelPrice(provider: text(provider), model: text(name),
                                     aliases: text(aliases).components(separatedBy: ",").map {
                                         $0.trimmingCharacters(in: .whitespacesAndNewlines)
                                     }.filter { !$0.isEmpty },
                                     currency: text(currency).uppercased(), effectiveAt: effective,
                                     verifiedAt: max(effective, milliseconds(Date())), source: "local",
                                     scope: "User tariff", tiers: tiers)
            model.createPrice(version, completion: saved)
            return true
        }
    }
}
