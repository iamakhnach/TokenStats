import Foundation
import UserNotifications
import TokenStatsCore

final class LocalAlerts {
    static let enabledKey = "localAlertsEnabled"
    static let thresholdKey = "dailyCostAlertThreshold"
    private let model: AppModel
    private let tr: (String, String) -> String
    private var timer: Timer?
    private var lastAnalysis = Date.distantPast
    private var lastCatalog = 0
    private var lastSourceError = false
    private var pending = Set<String>()

    init(model: AppModel, translate: @escaping (String, String) -> String) {
        self.model = model
        self.tr = translate
    }

    var enabled: Bool { model.defaults.bool(forKey: Self.enabledKey) }

    func toggle(completion: @escaping (Bool) -> Void) {
        if enabled {
            model.defaults.set(false, forKey: Self.enabledKey)
            stop()
            UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
            completion(true)
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.model.defaults.set(granted, forKey: Self.enabledKey)
                if granted { self.start() }
                completion(granted)
            }
        }
    }

    func start() {
        guard enabled, !model.offline, Bundle.main.bundleURL.pathExtension == "app" else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3_600, repeats: true) { [weak self] _ in self?.evaluate(force: true) }
        timer?.tolerance = 300
        evaluate(force: true)
    }

    func stop() { timer?.invalidate(); timer = nil }

    func changed() {
        guard enabled, !model.offline, Bundle.main.bundleURL.pathExtension == "app" else { return }
        if model.catalogRevision > lastCatalog {
            lastCatalog = model.catalogRevision
            send("catalog-\(day(Date()))", tr("Обновлены модели и цены", "Models and prices updated"),
                 tr("Новые версии сохранены в локальном каталоге.", "New versions are in the local catalog."))
        }
        let sourceError = ["watchError", "sourceError", "databaseError"].contains(model.scanStatus)
        if sourceError && !lastSourceError {
            send("source-error-\(day(Date()))", tr("Проверьте сбор статистики", "Check usage collection"),
                 tr("TokenStats обнаружил ошибку источника или базы.", "TokenStats detected a source or database error."))
        }
        if model.scanStatus != "scanning" { lastSourceError = sourceError }
        let previous = Set(model.defaults.stringArray(forKey: "notifiedToolSources") ?? [])
        if !model.activeSources.isEmpty, model.activeSources != previous {
            let newSources = model.activeSources.subtracting(previous)
            if !previous.isEmpty {
                for source in newSources {
                    send("source-" + source, tr("Новый источник", "New source"), source)
                }
            }
            model.defaults.set(Array(previous.union(model.activeSources)), forKey: "notifiedToolSources")
        }
        if model.scanStatus == "ready" { evaluate(force: false) }
    }

    private func evaluate(force: Bool) {
        guard enabled, force || Date().timeIntervalSince(lastAnalysis) >= 900 else { return }
        lastAnalysis = Date()
        model.notificationReport { [weak self] report in
            guard let self, self.enabled, let report else { return }
            self.evaluate(report)
        }
    }

    private func evaluate(_ report: FinanceReport) {
        let now = Date()
        for plan in report.activeSubscriptions {
            if let next = plan.nextPayment, let future = Calendar.current.date(byAdding: .day, value: 3, to: now),
               next > milliseconds(now), next <= milliseconds(future) {
                send("payment-\(plan.id)-\(next)", tr("Скоро платёж по подписке", "Subscription payment due soon"),
                     plan.service + " · " + money(plan.estimatedFee))
            }
            if let difference = plan.difference, difference.amount.value >= 0 {
                send("covered-\(plan.id)-\(plan.window.start)", tr("Подписка вышла на окупаемость", "Subscription reached break-even"),
                     plan.service + " · " + money(plan.equivalent.knownSubtotal))
            }
        }
        guard let value = model.defaults.string(forKey: Self.thresholdKey),
              let threshold = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              threshold > 0 else { return }
        let total = report.bySource.values.compactMap { $0.knownSubtotal?.amount.value }.reduce(Decimal.zero, +)
        if total >= threshold {
            send("threshold-\(report.currency)-\(day(now))", tr("Дневной порог API достигнут", "Daily API threshold reached"),
                 money(Money(total, currency: report.currency)))
        }
    }

    private func send(_ identifier: String, _ title: String, _ body: String) {
        let sent = model.defaults.stringArray(forKey: "sentLocalAlerts") ?? []
        guard !sent.contains(identifier), pending.insert(identifier).inserted else { return }
        let notice = UNMutableNotificationContent()
        notice.title = title
        notice.body = body
        let request = UNNotificationRequest(identifier: identifier, content: notice, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pending.remove(identifier)
                guard error == nil else { return }
                var history = self.model.defaults.stringArray(forKey: "sentLocalAlerts") ?? []
                history.append(identifier)
                self.model.defaults.set(Array(history.suffix(300)), forKey: "sentLocalAlerts")
            }
        }
    }

    private func day(_ date: Date) -> String {
        String(milliseconds(Calendar.current.startOfDay(for: date)))
    }
}
