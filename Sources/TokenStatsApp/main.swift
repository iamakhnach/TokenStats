import AppKit
import UniformTypeIdentifiers
import ServiceManagement
import UserNotifications
import Darwin
import TokenStatsCore

final class TokenStatsDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model: AppModel
    private let smoke: Bool
    private let liveSmoke: Bool
    private let backgroundSmoke: Bool
    private let editorsSmoke: Bool
    private let yearSmoke: URL?
    private var smokeWindowLoaded = false
    private let compact = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let compactPopover = NSPopover()
    private let compactPanel = CompactPanel()
    private var compactLocalMonitor: Any?
    private var compactGlobalMonitor: Any?
    private lazy var updates = UpdateController(defaults: model.defaults) { [weak self] in self?.tr($0, $1) ?? $1 }
    private lazy var localAlerts = LocalAlerts(model: model) { [weak self] in self?.tr($0, $1) ?? $1 }
    private var dashboard: Dashboard?
    private var actionsMenu: NSMenu?
    private var uiRefresh: DispatchWorkItem?

    init(model: AppModel, smoke: Bool, liveSmoke: Bool, backgroundSmoke: Bool, editorsSmoke: Bool, yearSmoke: URL?) {
        self.model = model
        self.smoke = smoke
        self.liveSmoke = liveSmoke
        self.backgroundSmoke = backgroundSmoke
        self.editorsSmoke = editorsSmoke
        self.yearSmoke = yearSmoke
    }

    private func tr(_ russian: String, _ english: String) -> String {
        let language = model.defaults.string(forKey: AppModel.languageKey) ?? "system"
        return (language == "ru" || (language == "system" && Locale.preferredLanguages.first?.hasPrefix("ru") == true))
            ? russian : english
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyTheme()
        model.onChange = { [weak self] in self?.changed() }
        makeMainMenu()
        compactPopover.behavior = .applicationDefined
        compactPopover.delegate = self
        compactPopover.animates = !smoke
        compact.button?.target = self
        compact.button?.action = #selector(toggleCompactPanel)
        refreshMenu()
        model.startWatching()
        model.scheduleUpdates()
        if !smoke {
            localAlerts.start()
            updates.onChange = { [weak self] in self?.refreshMenu() }
            updates.schedule()
        }
        if liveSmoke || editorsSmoke || yearSmoke != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 40) { exit(1) }
        }
        if backgroundSmoke {
            print("TokenStats background menu ready")
            fflush(stdout)
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self, let anchor = self.compact.button else { return }
                self.toggleCompactPanel()
                let shown = self.compactPopover.isShown && self.compactPopover.positioningRect.equalTo(anchor.bounds)
                    && self.compactPanel.view.window != nil
                if shown, let output = ProcessInfo.processInfo.environment["TOKENSTATS_PANEL_SCREENSHOT"] {
                    let panel = self.compactPanel.view
                    panel.layoutSubtreeIfNeeded()
                    if let bitmap = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) {
                        panel.effectiveAppearance.performAsCurrentDrawingAppearance {
                            panel.cacheDisplay(in: panel.bounds, to: bitmap)
                        }
                        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output))
                    }
                }
                guard shown else { self.finishSmoke(false); return }
                let outside = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 140, height: 100),
                                       styleMask: [.titled], backing: .buffered, defer: false)
                outside.center()
                outside.orderFront(nil)
                guard let click = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 15, y: 15),
                                                     modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: outside.windowNumber, context: nil,
                                                     eventNumber: 1, clickCount: 1, pressure: 1)
                else { self.finishSmoke(false); return }
                NSApp.postEvent(click, atStart: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    outside.orderOut(nil)
                    self.finishSmoke(!self.compactPopover.isShown && self.compactLocalMonitor == nil
                                     && self.compactGlobalMonitor == nil)
                }
            }
        } else if smoke || CommandLine.arguments.contains("--show") { openDashboard() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openDashboard()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopCompactEventMonitoring()
        model.stop()
        localAlerts.stop()
        updates.stop()
    }

    private func makeMainMenu() {
        let menu = NSMenu()
        let root = NSMenuItem()
        let app = NSMenu()
        app.addItem(item(tr("О TokenStats", "About TokenStats"), #selector(about)))
        app.addItem(item(tr("Проверить обновления приложения", "Check for app updates"), #selector(checkAppUpdate)))
        app.addItem(.separator())
        let quit = NSMenuItem(title: tr("Выйти из TokenStats", "Quit TokenStats"),
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        app.addItem(quit)
        root.submenu = app
        menu.addItem(root)
        NSApp.mainMenu = menu
    }

    private func item(_ title: String, _ action: Selector, value: String? = nil, selected: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = value
        item.state = selected ? .on : .off
        return item
    }

    private func changed() {
        refreshMenu()
        if !smoke { localAlerts.changed() }
        if model.scanStatus == "ready" || model.scanStatus == "sourceError" { updateCompactFinance() }
        if liveSmoke, model.priceStatus == "priceError" { finishSmoke(false) }
        if liveSmoke, smokeWindowLoaded, model.priceStatus == "updated" { finishSmoke(true) }
        guard dashboard != nil, model.scanStatus != "scanning", uiRefresh == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.uiRefresh = nil
            self?.dashboard?.reload()
        }
        uiRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func scanMessage() -> String {
        switch model.scanStatus {
        case "scanning": return tr("Импорт…", "Importing…")
        case "ready": return tr("Сбор активен", "Collection active")
        case "sourceError":
            return tr("Ошибок источников: ", "Source errors: ") + String(model.sourceFailures)
        case "watchError": return tr("Наблюдение недоступно", "Unable to watch sources")
        case "databaseError": return tr("Ошибка базы данных", "Database error")
        default: return tr("Ожидание", "Idle")
        }
    }

    private func priceMessage() -> String {
        switch model.priceStatus {
        case "updating": return tr("Загрузка каталога…", "Downloading catalog…")
        case "updated": return tr("Каталог проверен", "Catalog checked")
        case "priceError": return tr("Обновление не удалось. Сохранён локальный каталог.", "Update failed. Local catalog retained.")
        default:
            if let date = model.defaults.object(forKey: "lastSuccessfulCatalogRefresh") as? Date {
                return tr("Последняя проверка: ", "Last checked: ") + date.formatted(date: .abbreviated, time: .shortened)
            }
            return model.defaults.bool(forKey: AppModel.automaticKey)
                ? tr("Автообновление включено", "Automatic updates enabled")
                : tr("Автообновление выключено", "Automatic updates disabled")
        }
    }

    private var compactFinance: FinanceReport?
    private var lastCompactFinance = Date.distantPast
    private var computingCompactFinance = false

    private func updateCompactFinance() {
        guard !smoke, !computingCompactFinance,
              Date().timeIntervalSince(lastCompactFinance) >= 60 else { return }
        lastCompactFinance = Date()
        computingCompactFinance = true
        model.notificationReport { [weak self] report in
            guard let self else { return }
            self.computingCompactFinance = false
            self.compactFinance = report
            self.refreshMenu()
        }
    }

    private func compactAPICost() -> Money? {
        compactFinance?.apiEstimateKnownSubtotal
    }

    private func refreshMenu() {
        let image = NSImage(systemSymbolName: "chart.bar.xaxis", accessibilityDescription: "TokenStats")
        image?.isTemplate = true
        compact.button?.image = image
        let metric = model.defaults.string(forKey: AppModel.menuKey)
        compact.button?.title = metric == "tokens" ? " " + number(model.today.tokens)
            : metric == "events" ? " " + number(model.today.events)
            : metric == "api" ? " " + money(compactAPICost()) : ""
        compact.button?.setAccessibilityLabel(tr("Открыть меню TokenStats", "Open TokenStats menu"))
        compact.button?.toolTip = tr("Открыть меню TokenStats", "Open TokenStats menu")
        dashboard?.updateStatus(scanMessage() + " · " + priceMessage())
        if compactPopover.isShown { populateCompactPanel() }
    }

    private func populateCompactPanel() {
        let plans = (compactFinance?.activeSubscriptions ?? []).map { plan in
            let summary = tr("API за цикл ", "API this cycle ") + money(plan.equivalent.knownSubtotal)
                + " · " + tr("Окупаемость ", "Break-even ") + percentage(plan.coverageRatio?.value)
            let difference = plan.difference.map {
                ($0.amount.value >= 0 ? tr("Экономия ", "Savings ") : tr("Переплата ", "Extra cost "))
                    + money(Money(abs($0.amount.value), currency: $0.currency))
            }
            return (name: plan.service, summary: summary, difference: difference)
        }
        let status: (String, NSColor)
        switch model.scanStatus {
        case "ready": status = ("checkmark.circle.fill", .systemGreen)
        case "scanning": status = ("arrow.triangle.2.circlepath", .systemBlue)
        case "sourceError", "watchError", "databaseError": status = ("exclamationmark.triangle.fill", .systemOrange)
        default: status = ("clock", .secondaryLabelColor)
        }
        let coverage = compactFinance.flatMap { report in
            report.apiEstimateMissingEvents > 0 ? tr("Оценка частичная", "Partial estimate") : nil
        }
        compactPanel.update(
            today: tr("Сегодня", "Today"), tokenTitle: tr("Токены", "Tokens"), tokens: number(model.today.tokens),
            eventLabel: tr("События ", "Events ") + number(model.today.events),
            api: money(compactAPICost()), apiLabel: tr("Оценка по API", "API estimate"), coverage: coverage,
            plans: plans, status: scanMessage(), statusIcon: status.0, statusColor: status.1, catalog: priceMessage(),
            updateTitle: updates.hasUpdate ? tr("Доступно обновление…", "Update available…") : nil,
            openTitle: tr("Открыть TokenStats", "Open TokenStats"), importTitle: tr("Импортировать", "Import now"),
            pricesTitle: tr("Обновить тарифы", "Refresh prices"),
            settingsTitle: tr("Настройки", "Settings"), quitTitle: tr("Выйти", "Quit"),
            target: self, open: #selector(openFromCompactPanel), scan: #selector(scan),
            refresh: #selector(refreshPrices), settings: #selector(compactSettings(_:)),
            quit: #selector(quit), update: #selector(updateFromCompactPanel)
        )
        if compactPopover.contentViewController !== compactPanel {
            compactPopover.contentViewController = compactPanel
        }
        compactPopover.contentSize = compactPanel.preferredContentSize
    }

    @objc private func toggleCompactPanel() {
        if compactPopover.isShown {
            compactPopover.performClose(nil)
        } else if let button = compact.button {
            populateCompactPanel()
            compactPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if compactPopover.isShown { startCompactEventMonitoring() }
        }
    }

    private func startCompactEventMonitoring() {
        stopCompactEventMonitoring()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        compactGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.compactPopover.performClose(nil)
        }
        compactLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [clicks, .keyDown]) { [weak self] event in
            guard let self, self.compactPopover.isShown else { return event }
            if event.type == .keyDown {
                guard event.keyCode == 53 else { return event }
                self.compactPopover.performClose(nil)
                return nil
            }
            if let panelWindow = self.compactPanel.view.window, event.window === panelWindow { return event }
            if let anchor = self.compact.button, let anchorWindow = anchor.window,
               event.window === anchorWindow, anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil)) {
                return event
            }
            self.compactPopover.performClose(nil)
            return event
        }
    }

    private func stopCompactEventMonitoring() {
        if let compactLocalMonitor { NSEvent.removeMonitor(compactLocalMonitor) }
        if let compactGlobalMonitor { NSEvent.removeMonitor(compactGlobalMonitor) }
        compactLocalMonitor = nil
        compactGlobalMonitor = nil
    }

    func popoverDidClose(_ notification: Notification) {
        stopCompactEventMonitoring()
    }

    @objc private func openFromCompactPanel() {
        compactPopover.performClose(nil)
        openDashboard()
    }

    @objc private func updateFromCompactPanel() {
        compactPopover.performClose(nil)
        showAppUpdate()
    }

    @objc private func compactSettings(_ sender: NSButton) {
        preferencesMenu().popUp(positioning: nil, at: NSPoint(x: sender.bounds.minX, y: sender.bounds.minY), in: sender)
    }

    private func preferencesMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(item(tr("Автообновление моделей и цен", "Automatically update models and prices"),
                          #selector(toggleAutomatic), selected: model.defaults.bool(forKey: AppModel.automaticKey)))
        if Bundle.main.bundleURL.pathExtension == "app" {
            menu.addItem(item(tr("Локальные уведомления", "Local notifications"),
                              #selector(toggleNotifications), selected: localAlerts.enabled))
            menu.addItem(item(tr("Дневной порог API…", "Daily API threshold…"), #selector(setAlertThreshold)))
        }
        if Bundle.main.bundleURL.pathExtension == "app" {
            menu.addItem(item(tr("Пробное уведомление…", "Send test notification…"), #selector(testNotification)))
        }
        menu.addItem(item(tr("Проверить обновления приложения", "Check for app updates"), #selector(checkAppUpdate)))
        menu.addItem(item(tr("Настройки обновлений приложения…", "App update settings…"), #selector(updateSettings)))
        let groups: [(String, String, Selector, [(String, String)])] = [
            (tr("Оформление", "Appearance"), AppModel.themeKey, #selector(setAppearance),
             [(tr("Системное", "System"), "system"), (tr("Светлое", "Light"), "light"), (tr("Тёмное", "Dark"), "dark")]),
            (tr("Язык", "Language"), AppModel.languageKey, #selector(setLanguage),
             [(tr("Системный", "System"), "system"), ("Русский", "ru"), ("English", "en")]),
            (tr("Строка меню", "Menu bar"), AppModel.menuKey, #selector(setMetric),
             [(tr("Значок", "Icon"), "icon"), (tr("Токены", "Tokens"), "tokens"), (tr("События", "Events"), "events"), (tr("Эквивалент API сегодня", "API equivalent today"), "api")])
        ]
        for (title, key, action, values) in groups {
            let group = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for (name, value) in values {
                submenu.addItem(item(name, action, value: value, selected: model.defaults.string(forKey: key) == value))
            }
            group.submenu = submenu
            menu.addItem(group)
        }
        if Bundle.main.bundleURL.pathExtension == "app" {
            menu.addItem(item(tr("Запускать при входе", "Launch at login"), #selector(toggleLogin),
                              selected: SMAppService.mainApp.status == .enabled))
        }
        menu.addItem(.separator())
        menu.addItem(item(tr("Выбрать журналы Codex…", "Choose Codex logs…"), #selector(chooseSource), value: AppModel.codexKey))
        menu.addItem(item(tr("Выбрать журналы Claude…", "Choose Claude logs…"), #selector(chooseSource), value: AppModel.claudeKey))
        menu.addItem(item(tr("Выбрать сессии Gemini CLI…", "Choose Gemini CLI sessions…"), #selector(chooseSource), value: AppModel.geminiKey))
        menu.addItem(item(tr("Выбрать базу OpenCode…", "Choose OpenCode database…"), #selector(chooseSource), value: AppModel.openCodeKey))
        for source in AdditionalSource.allCases {
            menu.addItem(item(tr("Выбрать источник ", "Choose source ") + source.name + "…",
                              #selector(chooseSource), value: source.settingKey))
        }
        menu.addItem(item(tr("Импортировать выгрузку Cursor…", "Import Cursor billing export…"), #selector(importCursor)))
        menu.addItem(item(tr("Импортировать ответы Ollama…", "Import Ollama responses…"),
                          #selector(importLocalResponses(_:)), value: LocalUsageImporter.Runtime.ollama.rawValue))
        menu.addItem(item(tr("Импортировать ответы LM Studio…", "Import LM Studio responses…"),
                          #selector(importLocalResponses(_:)), value: LocalUsageImporter.Runtime.lmStudio.rawValue))
        menu.addItem(item(tr("Установить сборщик Copilot CLI…", "Install Copilot CLI collector…"), #selector(installCopilot)))
        menu.addItem(item(tr("Сбросить пути источников", "Reset source paths"), #selector(resetSources)))
        menu.addItem(item(tr("Хранение истории…", "History retention…"), #selector(setRetention)))
        menu.addItem(item(tr("Диагностика источников…", "Source diagnostics…"), #selector(showDiagnostics)))
        menu.addItem(item(tr("Открыть локальные данные", "Open local data folder"), #selector(showDataFolder)))
        return menu
    }

    @objc private func openDashboard() {
        if let dashboard {
            dashboard.showWindow(nil)
            dashboard.window?.makeKeyAndOrderFront(nil)
        } else {
            let window = Dashboard(model: model, localized: { [weak self] in self?.tr($0, $1) ?? $1 })
            window.released = { [weak self] in self?.dashboard = nil }
            window.actions = { [weak self] in self?.openActions() }
            dashboard = window
            if smoke {
                window.onLoaded = { [weak self] success in
                    guard let self else { return }
                    if let target = self.yearSmoke, success, !self.smokeWindowLoaded, let dashboard = self.dashboard {
                        self.smokeWindowLoaded = true
                        dashboard.verifyYear(folder: target) { self.finishSmoke($0) }
                        return
                    }
                    if self.editorsSmoke && success && !self.smokeWindowLoaded, let dashboard = self.dashboard {
                        self.smokeWindowLoaded = true
                        dashboard.verifyEditorSheets { self.finishSmoke($0) }
                        return
                    }
                    self.smokeWindowLoaded = success
                    if !success || (!self.liveSmoke && !self.editorsSmoke) || self.model.priceStatus == "updated" {
                        self.finishSmoke(success)
                    }
                }
            }
            window.showWindow(nil)
            window.reload()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func finishSmoke(_ success: Bool) {
        if success {
            if backgroundSmoke { print("TokenStats background menu check passed") }
            else if editorsSmoke { print("TokenStats finance editors, tariff calculator and history filters opened") }
            else if yearSmoke != nil { print("TokenStats year range and history paging passed") }
            else {
                print(liveSmoke ? "TokenStats window, menu and live automatic catalog refresh passed"
                                : "TokenStats AppKit window and menu loaded")
            }
        } else { print("TokenStats smoke check failed") }
        model.stop()
        if yearSmoke == nil { try? FileManager.default.removeItem(at: model.folder) }
        exit(success ? 0 : 1)
    }

    @objc private func toggleLogin() {
        do {
            let service = SMAppService.mainApp
            if service.status == .enabled { try service.unregister() }
            else if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            else { try service.register() }
            refreshMenu()
        } catch { alert(tr("Не удалось изменить запуск при входе", "Unable to change launch at login")) }
    }

    private func openActions() {
        guard let view = dashboard?.window?.contentView else { return }
        let menu = NSMenu()
        menu.addItem(item(tr("Обновить модели и цены", "Refresh models and prices"), #selector(refreshPrices)))
        menu.addItem(item(tr("Добавить подписку…", "Add subscription…"), #selector(addSubscription)))
        menu.addItem(item(tr("Добавить тариф…", "Add tariff…"), #selector(addTariff)))
        menu.addItem(item(tr("Калькулятор тарифа…", "Tariff calculator…"), #selector(calculateTariff)))
        menu.addItem(item(tr("Добавить курс…", "Add exchange rate…"), #selector(addRate)))
        menu.addItem(item(tr("Валюта отчёта…", "Reporting currency…"), #selector(changeCurrency)))
        menu.addItem(.separator())
        menu.addItem(item(tr("Импортировать профиль финансов…", "Import finance profile…"), #selector(loadJSON), value: "profile"))
        menu.addItem(item(tr("Добавить версии тарифов…", "Import price versions…"), #selector(loadJSON), value: "catalog"))
        menu.addItem(.separator())
        menu.addItem(item(tr("Экспорт CSV…", "Export CSV…"), #selector(saveFile), value: "csv"))
        menu.addItem(item(tr("Экспорт JSON…", "Export JSON…"), #selector(saveFile), value: "json"))
        menu.addItem(item(tr("Резервная копия базы…", "Back up database…"), #selector(saveFile), value: "backup"))
        menu.addItem(item(tr("Восстановить базу…", "Restore database…"), #selector(restore)))
        let preferences = NSMenuItem(title: tr("Настройки", "Settings"), action: nil, keyEquivalent: "")
        preferences.submenu = preferencesMenu()
        menu.addItem(preferences)
        actionsMenu = menu
        menu.popUp(positioning: nil, at: view.convert(view.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil), in: view)
        actionsMenu = nil
    }

    @objc private func setRetention() {
        NSApp.activate(ignoringOtherApps: true)
        let dialog = NSAlert()
        dialog.messageText = tr("Хранение истории TokenStats", "TokenStats history retention")
        dialog.informativeText = tr("0 хранит историю без ограничения. Положительное число ограничивает хранение днями.",
                                    "Use 0 for unlimited history, or enter a positive number of days.")
        let input = NSTextField(string: String(model.defaults.integer(forKey: AppModel.retentionKey)))
        input.frame = NSRect(x: 0, y: 0, width: 140, height: 24)
        dialog.accessoryView = input
        dialog.addButton(withTitle: tr("Продолжить", "Continue"))
        dialog.addButton(withTitle: tr("Отмена", "Cancel"))
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        guard let days = Int(input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              (0...3_660).contains(days) else {
            alert(tr("Введите число от 0 до 3660", "Enter a number from 0 to 3660"))
            return
        }
        if days > 0 {
            let confirmation = NSAlert()
            confirmation.messageText = tr("Удалить старые события из TokenStats?", "Remove older events from TokenStats?")
            confirmation.informativeText = tr("Будут удалены записи старше выбранного периода. Исходные журналы инструментов не меняются.",
                                             "Records older than the selected period will be removed. Source logs are preserved.")
            confirmation.addButton(withTitle: tr("Отмена", "Cancel"))
            confirmation.addButton(withTitle: tr("Применить срок хранения", "Apply retention"))
            guard confirmation.runModal() == .alertSecondButtonReturn else { return }
        }
        model.setRetention(days: days) { [weak self] ok in
            guard let self else { return }
            if ok { self.model.scan(); self.dashboard?.reload() }
            else { self.alert(self.tr("Не удалось изменить срок хранения", "Unable to update retention")) }
        }
    }

    @objc private func testNotification() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                    self.alert(self.tr("Разрешите уведомления в настройках macOS.", "Allow notifications in macOS settings."))
                    return
                }
                let content = UNMutableNotificationContent()
                content.title = "TokenStats"
                content.body = self.tr("Пробное уведомление", "Test notification")
                UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: "tokenstats-test-" + UUID().uuidString, content: content, trigger: nil)
                )
            }
        }
    }

    @objc private func toggleNotifications() {
        localAlerts.toggle { [weak self] success in
            guard let self else { return }
            self.refreshMenu()
            if !success { self.alert(self.tr("Уведомления не разрешены в macOS", "macOS notifications are not authorized")) }
        }
    }

    @objc private func setAlertThreshold() {
        NSApp.activate(ignoringOtherApps: true)
        let dialog = NSAlert()
        dialog.messageText = tr("Дневной порог API", "Daily API threshold")
        dialog.informativeText = tr("Введите сумму в валюте отчёта. Пустое поле отключает порог.",
                                    "Enter an amount in the reporting currency. An empty field disables the threshold.")
        let input = NSTextField(string: model.defaults.string(forKey: LocalAlerts.thresholdKey) ?? "")
        input.frame = NSRect(x: 0, y: 0, width: 220, height: 24)
        dialog.accessoryView = input
        dialog.addButton(withTitle: tr("Сохранить", "Save"))
        dialog.addButton(withTitle: tr("Отмена", "Cancel"))
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        let value = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        if value.isEmpty { model.defaults.removeObject(forKey: LocalAlerts.thresholdKey); return }
        guard value.range(of: #"^[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
              let amount = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")), amount > 0 else {
            alert(tr("Введите положительную сумму", "Enter a positive amount"))
            return
        }
        model.defaults.set(value, forKey: LocalAlerts.thresholdKey)
    }

    @objc private func checkAppUpdate() { updates.check(interactive: true) }
    @objc private func showAppUpdate() { updates.showPending() }
    @objc private func updateSettings() { updates.settings() }

    @objc private func about() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "TokenStats", .applicationVersion: AppUpdates.version
        ])
    }

    @objc private func addSubscription() { dashboard?.addSubscription() }
    @objc private func calculateTariff() { dashboard?.calculateTariff() }
    @objc private func addTariff() { dashboard?.addTariff() }
    @objc private func addRate() { dashboard?.addRate() }
    @objc private func changeCurrency() { dashboard?.changeCurrency() }

    @objc private func refreshPrices() { model.refreshPrices(force: true) }
    @objc private func scan() { model.scan() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func toggleAutomatic() {
        model.defaults.set(!model.defaults.bool(forKey: AppModel.automaticKey), forKey: AppModel.automaticKey)
        model.scheduleUpdates()
        refreshMenu()
    }

    private func applyTheme() {
        let theme = model.defaults.string(forKey: AppModel.themeKey)
        NSApp.appearance = theme == "light" ? NSAppearance(named: .aqua)
            : theme == "dark" ? NSAppearance(named: .darkAqua) : nil
    }

    @objc private func setAppearance(_ sender: NSMenuItem) {
        model.defaults.set(sender.representedObject, forKey: AppModel.themeKey)
        applyTheme()
        refreshMenu()
    }

    @objc private func setLanguage(_ sender: NSMenuItem) {
        model.defaults.set(sender.representedObject, forKey: AppModel.languageKey)
        makeMainMenu()
        refreshMenu()
        if let current = dashboard {
            current.close()
            openDashboard()
        }
    }

    @objc private func setMetric(_ sender: NSMenuItem) {
        model.defaults.set(sender.representedObject, forKey: AppModel.menuKey)
        refreshMenu()
    }

    @objc private func importCursor() {
        NSApp.activate(ignoringOtherApps: true)
        let picker = NSOpenPanel()
        picker.message = tr("Выберите сохранённые JSON-страницы Cursor Billing Items v2.",
                            "Select saved Cursor Billing Items v2 JSON pages.")
        picker.allowedContentTypes = [.json]
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        picker.begin { [weak self] response in
            guard let self, response == .OK else { return }
            self.model.importCursor(picker.urls) { report in
                guard let report else {
                    self.alert(self.tr("Не удалось открыть базу TokenStats", "Unable to open the TokenStats database"))
                    return
                }
                self.dashboard?.reload()
                let result = self.tr("Добавлено или обновлено: ", "Added or updated: ") + String(report.events)
                let errors = report.failures > 0
                    ? self.tr(". Не прочитано файлов: ", ". Files not read: ") + String(report.failures) : ""
                self.alert(result + errors)
            }
        }
    }

    @objc private func importLocalResponses(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String,
              let runtime = LocalUsageImporter.Runtime(rawValue: value) else { return }
        compactPopover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        let picker = NSOpenPanel()
        picker.message = runtime == .ollama
            ? tr("Выберите сохранённые ответы локальных моделей Ollama.",
                 "Select saved inference responses from local Ollama models.")
            : tr("Выберите ответы локального LM Studio из /v1/chat/completions.",
                 "Select local LM Studio responses from /v1/chat/completions.")
        picker.allowedContentTypes = [.json] + ["jsonl", "ndjson"].compactMap { UTType(filenameExtension: $0) }
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        picker.begin { [weak self] response in
            guard let self, response == .OK else { return }
            self.model.importLocal(picker.urls, runtime: runtime) { report in
                guard let report else {
                    self.alert(self.tr("Не удалось открыть базу TokenStats", "Unable to open the TokenStats database"))
                    return
                }
                self.dashboard?.reload()
                var summary = self.tr("Добавлено: ", "Added: ") + number(Int64(report.events))
                if report.malformed > 0 {
                    summary += "\n" + self.tr("Неподходящих записей: ", "Unsupported records: ") + number(Int64(report.malformed))
                }
                if report.failures > 0 {
                    summary += "\n" + self.tr("Не прочитано файлов: ", "Files not read: ") + number(Int64(report.failures))
                }
                self.alert(summary)
            }
        }
    }

    @objc private func installCopilot() {
        NSApp.activate(ignoringOtherApps: true)
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let base = environment["COPILOT_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".copilot")
        let folder = base.appendingPathComponent("extensions/tokenstats-usage", isDirectory: true)
        let destination = folder.appendingPathComponent("extension.mjs")
        let dialog = NSAlert()
        dialog.messageText = tr("Добавить сборщик GitHub Copilot CLI?", "Add the GitHub Copilot CLI collector?")
        dialog.informativeText = tr(
            "Расширение записывает только модель, токены, время и идентификаторы. Сбор начнётся после перезапуска Copilot CLI.",
            "The extension records model, token counts, time and identifiers. It starts collecting after you restart Copilot CLI."
        )
        dialog.addButton(withTitle: tr("Отмена", "Cancel"))
        dialog.addButton(withTitle: tr("Установить", "Install"))
        guard dialog.runModal() == .alertSecondButtonReturn else { return }
        do {
            let resourceBundle = Bundle.main.resourceURL
                .flatMap { Bundle(url: $0.appendingPathComponent("TokenStats_TokenStatsApp.bundle")) }
                ?? Bundle.module
            guard let source = resourceBundle.url(forResource: "extension", withExtension: "mjs", subdirectory: "CopilotMetrics")
            else { throw CocoaError(.fileNoSuchFile) }
            if FileManager.default.fileExists(atPath: destination.path) {
                alert(tr("В этой папке уже есть расширение TokenStats.",
                         "This folder already contains a TokenStats extension."))
                return
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: destination)
            alert(tr("Сборщик установлен. Перезапустите Copilot CLI.", "Collector installed. Restart Copilot CLI."))
        } catch {
            alert(tr("Не удалось сохранить файл расширения.", "Unable to save the extension file."))
        }
    }

    @objc private func chooseSource(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = key != AppModel.openCodeKey && key != AdditionalSource.kilo.settingKey
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = key != AppModel.openCodeKey
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard let self, response == .OK, let first = panel.urls.first else { return }
            if key == AppModel.openCodeKey { model.defaults.set(first.path, forKey: key) }
            else { model.defaults.set(panel.urls.map(\.path), forKey: key) }
            model.startWatching()
        }
    }

    @objc private func resetSources() {
        for key in [AppModel.codexKey, AppModel.claudeKey, AppModel.geminiKey, AppModel.openCodeKey] { model.defaults.removeObject(forKey: key) }
        for source in AdditionalSource.allCases { model.defaults.removeObject(forKey: source.settingKey) }
        model.startWatching()
    }

    @objc private func showDiagnostics() {
        let header = model.lastScan.map {
            tr("Последний проход: ", "Last scan: ") + $0.formatted(date: .abbreviated, time: .shortened)
        } ?? scanMessage()
        var lines = model.lastReports.sorted { $0.key < $1.key }.map { name, report in
            let counts = tr("файлы / записи / пропуски / ошибки", "files / records / skipped / errors")
            let errors = report.errors.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
            let suffix = errors.isEmpty ? "" : " · " + errors
            return "\(name): \(report.files) / \(report.events) / \(report.malformed) / \(report.failures) · \(counts)\(suffix)"
        }
        lines.append("")
        lines.append(tr("Cursor: локальный импорт страниц Billing Items v2.",
                        "Cursor: local import of Billing Items v2 pages."))
        lines.append(tr("Copilot CLI: сбор с момента включения расширения.",
                        "Copilot CLI: collection starts after the extension is enabled."))
        let panel = NSAlert()
        panel.messageText = header
        panel.informativeText = lines.joined(separator: "\n")
        if let window = dashboard?.window { panel.beginSheetModal(for: window) }
        else { NSApp.activate(ignoringOtherApps: true); panel.runModal() }
    }

    @objc private func showDataFolder() { NSWorkspace.shared.open(model.folder) }

    @objc private func loadJSON(_ sender: NSMenuItem) {
        let asProfile = sender.representedObject as? String == "profile"
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            model.install(url, asProfile: asProfile) { ok in
                if ok { self.dashboard?.reload() }
                else { self.alert(self.tr("Файл не принят", "File was rejected")) }
            }
        }
    }

    @objc private func restore() {
        let picker = NSOpenPanel()
        picker.begin { [weak self] response in
            guard let self, response == .OK, let source = picker.url,
                  let window = dashboard?.window else { return }
            let confirmation = NSAlert()
            confirmation.messageText = tr("Заменить текущую базу?", "Replace the current database?")
            confirmation.informativeText = tr(
                "Текущая база будет сохранена в папке Recovery. Настройки и тарифы хранятся отдельно.",
                "The current database will be saved in Recovery. Settings and prices are stored separately."
            )
            confirmation.addButton(withTitle: tr("Отмена", "Cancel"))
            confirmation.addButton(withTitle: tr("Восстановить", "Restore"))
            confirmation.beginSheetModal(for: window) { answer in
                guard answer == .alertSecondButtonReturn else { return }
                self.model.restore(source) { ok in
                    if ok {
                        self.dashboard?.reload()
                        self.model.scan()
                    } else { self.alert(self.tr("Копия не восстановлена", "Backup could not be restored")) }
                }
            }
        }
    }

    @objc private func saveFile(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? String else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = action == "backup" ? "TokenStats-backup.sqlite" : "TokenStats.\(action)"
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            guard url.standardizedFileURL.resolvingSymlinksInPath() != model.databaseURL.standardizedFileURL.resolvingSymlinksInPath() else {
                alert(tr("Выберите отдельный файл", "Select a separate destination"))
                return
            }
            model.write(url, action: action, range: dashboard?.range ?? .latest(7)) { ok in
                if !ok { self.alert(self.tr("Не удалось сохранить файл", "Unable to save the file")) }
            }
        }
    }

    private func alert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        if let window = dashboard?.window { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }
}

umask(0o077)
if CommandLine.arguments.contains("--smoke-notification") {
    let center = UNUserNotificationCenter.current()
    center.getNotificationSettings { settings in
        if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
            let notice = UNMutableNotificationContent()
            notice.title = "TokenStats"
            notice.body = "Пробное уведомление"
            center.add(UNNotificationRequest(identifier: "tokenstats-qa-" + UUID().uuidString,
                                             content: notice, trigger: nil)) { error in
                print(error == nil ? "macOS accepted the local notification" : "macOS rejected the local notification")
                exit(error == nil ? 0 : 1)
            }
        } else {
            print("Notification authorization status: " + String(settings.authorizationStatus.rawValue))
            exit(0)
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { exit(1) }
    dispatchMain()
}
if CommandLine.arguments.contains("--smoke-github-update") {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TokenStats-release-check-" + UUID().uuidString)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let release = try AppUpdates.latest()
        guard release.asset?.browser_download_url != nil,
              ReleaseVersion(release.tag_name) == ReleaseVersion(AppUpdates.version),
              ReleaseVersion("0.10.0")! > ReleaseVersion("0.9.9")!
        else { throw UpdateError.invalidRelease }
        try AppUpdates.download(release, to: directory.appendingPathComponent(AppUpdates.assetName))
        print("Public GitHub Release discovery and SHA-256 download passed for " + release.tag_name)
    } catch {
        fputs("GitHub update smoke check failed.\n", stderr)
        exit(1)
    }
    exit(0)
}
let liveSmoke = CommandLine.arguments.contains("--smoke-live-feed")
let backgroundSmoke = CommandLine.arguments.contains("--smoke-background")
let editorsSmoke = CommandLine.arguments.contains("--smoke-finance-ui")
let yearSmoke = CommandLine.arguments.contains("--smoke-year")
    ? ProcessInfo.processInfo.environment["TOKENSTATS_YEAR_FIXTURE"].map { URL(fileURLWithPath: $0) }
    : nil
let smoke = liveSmoke || backgroundSmoke || editorsSmoke || yearSmoke != nil || CommandLine.arguments.contains("--smoke")
let defaults = smoke ? UserDefaults(suiteName: "local.tokenstats.smoke." + UUID().uuidString) ?? .standard : .standard
let folder: URL
if let yearSmoke {
    folder = yearSmoke
} else if smoke {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent("TokenStats-smoke-" + UUID().uuidString)
} else {
    folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TokenStats")
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = TokenStatsDelegate(
    model: AppModel(folder: folder, defaults: defaults, offline: smoke && !liveSmoke, importEnabled: !smoke),
    smoke: smoke, liveSmoke: liveSmoke, backgroundSmoke: backgroundSmoke, editorsSmoke: editorsSmoke, yearSmoke: yearSmoke
)
app.delegate = delegate
app.run()
