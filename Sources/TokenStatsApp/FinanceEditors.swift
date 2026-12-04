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
