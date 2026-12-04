import AppKit
import TokenStatsCore

private final class DashboardBackground: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

private final class ReadableHeaderCell: NSTableHeaderCell {
    override func draw(withFrame frame: NSRect, in controlView: NSView) {
        controlView.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.controlBackgroundColor.setFill()
            frame.fill()
            NSColor.separatorColor.setFill()
            NSRect(x: frame.maxX - 1, y: frame.minY + 4, width: 1, height: max(0, frame.height - 8)).fill()
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let title = NSAttributedString(string: stringValue, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.labelColor, .paragraphStyle: style
            ])
            let height = title.size().height
            title.draw(in: NSRect(x: frame.minX + 8, y: frame.midY - height / 2,
                                  width: max(0, frame.width - 22), height: height))
        }
    }
}

final class Dashboard: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let model: AppModel
    private let localized: (String, String) -> String
    private let metrics = NSStackView()
    private let chart = CostChart()
    private let subscriptionChart = SubscriptionChart()
    private var subscriptionChartHeight: NSLayoutConstraint?
    private let status = NSTextField(labelWithString: "")
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let table = NSTableView()
    private let tableScroll = NSScrollView()
    private var preferredWidths: [CGFloat] = []
    private var settledStatus = ""
    private let search = NSSearchField()
    private let tabs: NSSegmentedControl
    private let period = NSPopUpButton()
    private let pageBack = NSButton()
    private let pageNext = NSButton()
    private let pageNumber = NSTextField(labelWithString: "")
    private let pages = NSStackView()
    private var page = 0
    private var visibleHistory: [UsageEvent]?
    private var historyHasNext: Bool?
    private var historyRevision = 0
    private var historyDebounce: DispatchWorkItem?
    private var data: ViewSnapshot?
    private var rows: [[String]] = []
    private var filtered: [[String]] = []
    private var visibleIndices: [Int] = []
    private let inspect = NSButton()
    private let filterButton = NSButton()
    private var historyFilter = HistoryFilter()
    private let comparison = NSButton()
    private let grouping = NSPopUpButton()
    private let subscriptionView = NSPopUpButton()
    private var overviewRows: [(key: String, value: CostSummary)] = []
    private var custom: UsageRange?
    private var lastPreset = 1
    private var lastPeriodIndex = 1
    private var revision = 0
    private var loading = false
    private var refreshPending = false

    var released: (() -> Void)?
    var actions: (() -> Void)?
    var onLoaded: ((Bool) -> Void)?
    var range: UsageRange {
        if period.indexOfSelectedItem == 4, let custom { return custom }
        if lastPreset == 3 { return .year() }
        return .latest([1, 7, 30][lastPreset])
    }

    init(model: AppModel, localized: @escaping (String, String) -> String) {
        self.model = model
        self.localized = localized
        tabs = NSSegmentedControl(labels: [
            localized("Обзор", "Overview"), localized("Использование", "Usage"),
            localized("Подписки", "Subscriptions"), localized("Тарифы", "Prices")
        ], trackingMode: .selectOne, target: nil, action: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 610),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "TokenStats " + AppUpdates.version
        window.minSize = NSSize(width: 690, height: 505)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("TokenStatsDashboard")
        window.contentView = DashboardBackground(frame: window.contentView?.bounds ?? .zero)
        makeContent()
    }

    required init?(coder: NSCoder) { nil }

    private func makeContent() {
        guard let content = window?.contentView else { return }
        let layout = NSStackView()
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 12
        layout.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(layout)

        let title = NSTextField(labelWithString: "TokenStats")
        title.font = .systemFont(ofSize: 28, weight: .semibold)
        status.textColor = .secondaryLabelColor
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.font = .systemFont(ofSize: 12)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let version = NSTextField(labelWithString: "v" + AppUpdates.version)
        version.textColor = .secondaryLabelColor
        version.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let brand = NSImageView(image: NSImage(systemSymbolName: "chart.bar.xaxis", accessibilityDescription: nil) ?? NSImage())
        brand.symbolConfiguration = .init(pointSize: 23, weight: .semibold)
        brand.contentTintColor = .controlAccentColor
        let heading = NSStackView(views: [brand, title, version, status])
        heading.spacing = 14
        heading.alignment = .firstBaseline
        layout.addArrangedSubview(heading)

        tabs.target = self
        tabs.action = #selector(changeView)
        tabs.selectedSegment = 0
        period.addItems(withTitles: [
            localized("Сегодня", "Today"), localized("7 дней", "7 days"), localized("30 дней", "30 days"),
            localized("Последний год", "Last year"), localized("Выбрать даты…", "Custom dates…")
        ])
        period.target = self
        period.action = #selector(changePeriod)
        period.selectItem(at: 1)
        let settings = NSButton(title: localized("Действия", "Actions"), target: self, action: #selector(openActions))
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: settings.title)
        settings.imagePosition = .imageLeading
        let space = NSView()
        space.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let controls = NSStackView(views: [tabs, space, period, settings])
        controls.spacing = 10
        layout.addArrangedSubview(controls)

        metrics.alignment = .centerY
        metrics.spacing = 10
        metrics.distribution = .fillEqually
        layout.addArrangedSubview(metrics)
        layout.addArrangedSubview(chart)
        let chartHeight = chart.heightAnchor.constraint(equalToConstant: 94)
        chartHeight.priority = .defaultHigh
        chartHeight.isActive = true
        layout.addArrangedSubview(subscriptionChart)
        let comparisonHeight = subscriptionChart.heightAnchor.constraint(equalToConstant: 102)
        comparisonHeight.priority = .defaultHigh
        comparisonHeight.isActive = true
        subscriptionChartHeight = comparisonHeight

        search.placeholderString = localized("Фильтр по таблице", "Filter table")
        search.delegate = self
        search.sendsSearchStringImmediately = true
        inspect.title = localized("Детали", "Details")
        inspect.target = self
        inspect.action = #selector(inspectRow)
        inspect.isEnabled = false
        comparison.setButtonType(.switch)
        comparison.title = localized("Сравнить период", "Compare period")
        comparison.target = self
        comparison.action = #selector(compareChanged)
        grouping.addItems(withTitles: [
            localized("Инструменты", "Tools"), localized("Провайдеры", "Providers"),
            localized("Модели", "Models"), localized("Проекты", "Projects"), localized("Дни (UTC)", "Days (UTC)")
        ])
        grouping.target = self
        grouping.action = #selector(changeGrouping)
        filterButton.title = localized("Фильтры…", "Filters…")
        filterButton.target = self
        filterButton.action = #selector(editHistoryFilter)
        subscriptionView.addItems(withTitles: [
            localized("Сравнение сервисов", "Compare services"), localized("Планы и платежи", "Plans and payments")
        ])
        subscriptionView.target = self
        subscriptionView.action = #selector(changeGrouping)
        let filters = NSStackView(views: [search, inspect, comparison, grouping, subscriptionView, filterButton])
        filters.spacing = 10
        layout.addArrangedSubview(filters)
        pages.spacing = 8
        pageBack.title = localized("Назад", "Previous")
        pageNext.title = localized("Дальше", "Next")
        pageBack.target = self; pageBack.action = #selector(previousPage)
        pageNext.target = self; pageNext.action = #selector(nextPage)
        pageNumber.textColor = .secondaryLabelColor
        [pageBack, pageNumber, pageNext].forEach { pages.addArrangedSubview($0) }

        let scroll = tableScroll
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .noBorder
        scroll.documentView = table
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(inspectRow)
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 30
        table.style = .inset
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.backgroundColor = .controlBackgroundColor
        layout.addArrangedSubview(scroll)
        layout.addArrangedSubview(pages)
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 12)
        layout.addArrangedSubview(hint)

        NSLayoutConstraint.activate([
            layout.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            layout.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            layout.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            layout.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            heading.widthAnchor.constraint(equalTo: layout.widthAnchor),
            controls.widthAnchor.constraint(equalTo: layout.widthAnchor),
            metrics.widthAnchor.constraint(equalTo: layout.widthAnchor),
            chart.widthAnchor.constraint(equalTo: layout.widthAnchor),
            subscriptionChart.widthAnchor.constraint(equalTo: layout.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: layout.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 104),
            search.widthAnchor.constraint(equalToConstant: 210),
            hint.widthAnchor.constraint(equalTo: layout.widthAnchor)
        ])
        render()
    }

    private func metric(_ label: String, _ amount: String, note: String? = nil,
                        symbol: String = "waveform.path", tint: NSColor = .systemBlue) -> NSView {
        let title = NSTextField(labelWithString: label)
        title.textColor = .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.font = .systemFont(ofSize: 12)
        let value = NSTextField(labelWithString: amount)
        value.lineBreakMode = .byTruncatingTail
        value.toolTip = amount
        value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        value.font = .monospacedDigitSystemFont(ofSize: 21, weight: .medium)
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        icon.contentTintColor = tint
        let titleRow = NSStackView(views: [icon, title])
        titleRow.spacing = 7
        titleRow.alignment = .centerY
        let group = MetricCard(views: [titleRow, value])
        if let note {
            let caption = NSTextField(labelWithString: note)
            caption.font = .systemFont(ofSize: 11)
            caption.textColor = .secondaryLabelColor
            caption.lineBreakMode = .byTruncatingTail
            caption.toolTip = note
            caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            group.addArrangedSubview(caption)
        }
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 4
        group.edgeInsets = NSEdgeInsets(top: 11, left: 12, bottom: 11, right: 12)
        return group
    }

    func reload() {
        guard !loading else { refreshPending = true; return }
        loading = true
        revision += 1
        let request = revision
        status.stringValue = localized("Загрузка…", "Loading…")
        model.snapshot(range: range, compare: comparison.state == .on) { [weak self] result in
            guard let self, revision == request else { return }
            loading = false
            switch result {
            case .success(let value):
                data = value
                status.stringValue = settledStatus.isEmpty ? localized("Данные загружены", "Data loaded") : settledStatus
                if tabs.selectedSegment == 1, page != 0 || !search.stringValue.isEmpty || historyFilter != HistoryFilter() { loadHistory() }
                render()
                onLoaded?(true)
            case .failure:
                status.stringValue = localized("Не удалось прочитать локальные данные", "Unable to read local data")
                onLoaded?(false)
            }
            if refreshPending {
                refreshPending = false
                reload()
            }
        }
    }

    func updateStatus(_ value: String) {
        settledStatus = value
        status.stringValue = value
        status.toolTip = value
    }

    @objc private func changeView() {
        search.stringValue = ""
        resetHistory()
        table.sortDescriptors = []
        render()
        if tabs.selectedSegment == 1, historyFilter != HistoryFilter() { loadHistory() }
    }

    @objc private func compareChanged() { reload() }
    @objc private func changeGrouping() {
        table.sortDescriptors = []
        render()
    }

    @objc private func changePeriod() {
        if period.indexOfSelectedItem < 4 {
            lastPreset = max(0, period.indexOfSelectedItem)
            lastPeriodIndex = lastPreset
            resetHistory()
            reload()
            return
        }
        guard let window else { return }
        showDateRangeSheet(for: window)
    }

    @discardableResult
    private func showDateRangeSheet(for window: NSWindow) -> NSView {
        let current = custom ?? .latest(7)
        let from = datePicker(milliseconds: current.from)
        let through = datePicker(milliseconds: current.until - 1)
        let rows = [
            (NSTextField(labelWithString: localized("С", "From")), from),
            (NSTextField(labelWithString: localized("По включительно", "Through")), through)
        ]
        let rowHeight = ceil(max(28, from.fittingSize.height, through.fittingSize.height))
        let labelWidth = ceil(rows.map { $0.0.fittingSize.width }.max() ?? 0)
        let pickerWidth = ceil(max(from.fittingSize.width, through.fittingSize.width))
        let columnGap: CGFloat = 16
        let rowGap: CGFloat = 8
        // NSAlert sizes its accessory from its frame. Give each control its own row
        // before attaching it so the sheet has the full height on first layout.
        let form = NSView(frame: NSRect(x: 0, y: 0, width: labelWidth + columnGap + pickerWidth,
                                       height: 2 * rowHeight + rowGap))
        for (index, row) in rows.enumerated() {
            let (label, picker) = row
            let rowY = index == 0 ? rowHeight + rowGap : 0
            let labelHeight = ceil(label.fittingSize.height)
            let pickerHeight = ceil(picker.fittingSize.height)
            label.frame = NSRect(x: 0, y: rowY + (rowHeight - labelHeight) / 2,
                                 width: labelWidth, height: labelHeight)
            picker.frame = NSRect(x: labelWidth + columnGap, y: rowY + (rowHeight - pickerHeight) / 2,
                                  width: pickerWidth, height: pickerHeight)
            picker.setAccessibilityLabel(label.stringValue)
            form.addSubview(label)
            form.addSubview(picker)
        }
        let alert = NSAlert()
        alert.messageText = localized("Выбрать период", "Choose date range")
        alert.accessoryView = form
        alert.addButton(withTitle: localized("Применить", "Apply"))
        alert.addButton(withTitle: localized("Отмена", "Cancel"))
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard let self else { return }
            let calendar = Calendar.current
            let begin = calendar.startOfDay(for: from.dateValue)
            let final = calendar.startOfDay(for: through.dateValue)
            guard answer == .alertFirstButtonReturn, let end = calendar.date(byAdding: .day, value: 1, to: final),
                  begin < end, milliseconds(begin) >= 0 else {
                self.period.selectItem(at: self.lastPeriodIndex)
                if answer == .alertFirstButtonReturn {
                    DispatchQueue.main.async {
                        self.showDetails(self.localized("Проверьте даты", "Check the selected dates"), lines: [])
                    }
                }
                return
            }
            self.lastPeriodIndex = 4
            self.custom = UsageRange(from: milliseconds(begin), until: milliseconds(end))
            self.resetHistory()
            self.reload()
        }
        return form
    }

    private func datePicker(milliseconds: Int64) -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay]
        picker.dateValue = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        picker.sizeToFit()
        return picker
    }
    @objc private func openActions() { actions?() }
    func controlTextDidChange(_ obj: Notification) {
        guard tabs.selectedSegment == 1 else { applyFilter(); return }
        resetHistory()
        let work = DispatchWorkItem { [weak self] in self?.loadHistory() }
        historyDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(230), execute: work)
    }

    @objc private func editHistoryFilter() {
        guard let window else { return }
        let fields = [historyFilter.source, historyFilter.provider, historyFilter.model,
                      historyFilter.project, historyFilter.session].map { value -> NSTextField in
            let field = NSTextField(string: value)
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
            return field
        }
        let labels = [localized("Инструмент", "Tool"), localized("Провайдер", "Provider"),
                      localized("Модель", "Model"), localized("Проект", "Project path"),
                      localized("Сессия", "Session ID")]
        let funding: [Funding?] = [nil, .subscription, .api, .free, .local, .unknown]
        let payment = NSPopUpButton()
        payment.addItems(withTitles: funding.map { $0.map(localizedFunding) ?? localized("Любой", "Any") })
        payment.selectItem(at: funding.firstIndex(of: historyFilter.funding) ?? 0)
        let categories: [HistoryFilter.TokenCategory?] = [nil, .input, .reportedInput, .output, .cacheRead, .cacheWrite, .reasoning]
        let tokens = NSPopUpButton()
        tokens.addItems(withTitles: [localized("Любые", "Any"), localized("Обычный вход", "Uncached input"),
            localized("Вход по журналу", "Reported input"), localized("Выход", "Output"),
            localized("Чтение кэша", "Cache read"), localized("Запись кэша", "Cache write"),
            localized("Рассуждения", "Reasoning")])
        tokens.selectItem(at: categories.firstIndex(of: historyFilter.category) ?? 0)
        var controls: [[NSView]] = zip(labels, fields).map { [NSTextField(labelWithString: $0.0), $0.1] }
        controls.append([NSTextField(labelWithString: localized("Оплата", "Funding")), payment])
        controls.append([NSTextField(labelWithString: localized("Есть токены", "Has tokens")), tokens])
        let grid = NSGridView(views: controls)
        grid.rowSpacing = 8
        grid.columnSpacing = 12
        grid.frame.size = grid.fittingSize
        let dialog = NSAlert()
        dialog.messageText = localized("Фильтры истории", "History filters")
        dialog.informativeText = localized("Текстовые поля требуют точного совпадения. Пустое поле пропускает условие.",
                                           "Text fields match exact values. Leave a field blank to omit it.")
        dialog.accessoryView = grid
        dialog.addButton(withTitle: localized("Применить", "Apply"))
        dialog.addButton(withTitle: localized("Сбросить", "Reset"))
        dialog.addButton(withTitle: localized("Отмена", "Cancel"))
        dialog.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer != .alertThirdButtonReturn else { return }
            var filter = HistoryFilter()
            if answer == .alertFirstButtonReturn {
                let values = fields.map { $0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
                filter.source = values[0]; filter.provider = values[1]; filter.model = values[2]
                filter.project = values[3]; filter.session = values[4]
                filter.funding = funding[max(0, payment.indexOfSelectedItem)]
                filter.category = categories[max(0, tokens.indexOfSelectedItem)]
            }
            self.historyFilter = filter
            self.resetHistory()
            self.loadHistory()
        }
    }

    private func resetHistory() {
        historyRevision += 1
        historyDebounce?.cancel()
        page = 0
        visibleHistory = nil
        historyHasNext = nil
    }

    @objc private func previousPage() {
        guard page > 0 else { return }
        page -= 1
        loadHistory()
    }

    @objc private func nextPage() {
        guard historyHasNext ?? data?.hasMoreEvents ?? false else { return }
        page += 1
        loadHistory()
    }

    private func loadHistory() {
        historyRevision += 1
        let request = historyRevision
        pageBack.isEnabled = false
        pageNext.isEnabled = false
        model.history(range: range, page: page, search: search.stringValue, filter: historyFilter) { [weak self] result in
            guard let self, self.historyRevision == request, self.tabs.selectedSegment == 1 else { return }
            if case let .success(value) = result {
                self.visibleHistory = value.events
                self.historyHasNext = value.hasNext
            } else {
                self.visibleHistory = []
                self.historyHasNext = false
            }
            self.render()
        }
    }

    private var usageRows: [UsageEvent] { visibleHistory ?? data?.events ?? [] }
    func windowWillClose(_ notification: Notification) { released?() }

    private func render() {
        rows = []
        let sum = data?.finance
        chart.update(report: sum, label: localized("Оценка API по дням, накопительно", "API estimate by day, cumulative"),
                     feeLabel: localized("Платежи по подпискам за период", "Subscription payments in range"))
        grouping.isHidden = tabs.selectedSegment != 0
        subscriptionView.isHidden = tabs.selectedSegment != 2
        filterButton.isHidden = tabs.selectedSegment != 1
        comparison.isHidden = tabs.selectedSegment != 0
        filterButton.title = historyFilter == HistoryFilter() ? localized("Фильтры…", "Filters…")
            : localized("Фильтры включены…", "Filters active…")
        pages.isHidden = tabs.selectedSegment != 1
        pageBack.isEnabled = page > 0
        pageNext.isEnabled = historyHasNext ?? data?.hasMoreEvents ?? false
        pageNumber.stringValue = localized("Страница ", "Page ") + String(page + 1)
        chart.isHidden = tabs.selectedSegment != 0 || !chart.hasValues
        for view in metrics.arrangedSubviews { metrics.removeArrangedSubview(view); view.removeFromSuperview() }
        let events = data?.totals.events
        let missing = Int64(sum?.apiEstimateMissingEvents ?? 0)
        let payments = sum?.subscriptionPayments
        let apiNote = events.map {
            let applicable = max(0, $0 - Int64(sum?.localUsage?.events ?? 0))
            let covered = max(0, applicable - missing + Int64(sum?.apiEstimatePartialEvents ?? 0))
            guard applicable > 0 else { return localized("Нет событий для оценки API", "No events for API estimate") }
            return localized("С оценкой: ", "With estimate: ") + number(covered) + " / " + number(applicable)
        } ?? ""
        let subscriptionNote: String
        if data?.profile.subscriptions.isEmpty == true {
            subscriptionNote = localized("Добавь план в «Действиях»", "Add a plan from Actions")
        } else if let payments, payments.missingRates > 0 {
            subscriptionNote = localized("Без цены или курса: ", "Missing fee or rate: ") + number(Int64(payments.missingRates))
        } else {
            subscriptionNote = localized("По графику внесённых планов", "From saved billing schedules")
        }
        let subscriptionValue = payments?.events == 0 && data?.profile.subscriptions.isEmpty == false
            ? money(sum.map { Money(0, currency: $0.currency) })
            : money(payments?.knownSubtotal)
        [
            metric(localized("Потрачено токенов", "Tokens used"), number(data?.totals.tokens),
                   note: localized("Событий: ", "Events: ") + number(events), symbol: "square.stack.3d.up", tint: .systemPurple),
            metric(localized("Столько стоило бы по API", "Estimated API cost"), money(sum?.apiEstimateKnownSubtotal), note: apiNote, symbol: "chart.line.uptrend.xyaxis"),
            metric(localized("Платежи по подпискам", "Subscription payments"), subscriptionValue, note: subscriptionNote, symbol: "creditcard", tint: .systemTeal)
        ].forEach { metrics.addArrangedSubview($0) }

        if let prior = data?.previous, let sum, tabs.selectedSegment == 0 {
            let previousCount = prior.bySource.values.reduce(0) { $0 + $1.events }
            let thisCount = sum.bySource.values.reduce(0) { $0 + $1.events }
            let difference = Int64(thisCount - previousCount)
            metrics.addArrangedSubview(metric(localized("Изменение числа событий", "Change in events"),
                                               (difference > 0 ? "+" : "") + number(difference)))
        }
        let columns: [(String, CGFloat)]
        switch tabs.selectedSegment {
        case 1:
            columns = [(localized("Дата", "Time"), 142), (localized("Источник", "Source"), 90),
                       (localized("Модель", "Model"), 182), (localized("Вход", "Input"), 86),
                       (localized("Выход", "Output"), 86), (localized("Кэш", "Cache read"), 86),
                       (localized("Проект", "Project"), 150)]
            rows = usageRows.map { event in
                [Date(timeIntervalSince1970: Double(event.timestampMilliseconds) / 1000)
                    .formatted(date: .numeric, time: .omitted), event.key.source, event.model ?? "—",
                 number(event.tokens.uncachedInput ?? (event.funding == .local ? event.tokens.reportedInput : nil)),
                 number(event.tokens.output), number(event.tokens.cacheRead),
                 event.project.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "—"]
            }
            hint.stringValue = localized("Поиск по всему периоду. Экспорт включает все события в диапазоне.",
                                         "Search covers the full range. Exports include every event in the range.")
        case 2 where subscriptionView.indexOfSelectedItem == 0:
            columns = [(localized("Сервис", "Service"), 115), (localized("Подписка", "Subscription"), 110),
                       (localized("По API", "Via API"), 125), (localized("Разница", "Difference"), 125),
                       (localized("Окупаемость", "Break-even"), 100)]
            rows = (sum?.serviceComparisons ?? []).map { entry in
                let partial = entry.incompleteEvents > 0 || entry.hasSharedSources
                let fee = money(entry.payments.knownSubtotal) + (entry.payments.missingRates > 0 ? " *" : "")
                let api = money(entry.apiEstimate) + (entry.apiEstimate != nil && partial ? " *" : "")
                let difference = money(entry.difference) + (entry.difference != nil && partial ? " *" : "")
                let ratio = percentage(entry.ratio?.value) + (entry.ratio != nil && partial ? " *" : "")
                return [entry.service, fee, api, difference, ratio]
            }
            if rows.isEmpty {
                hint.stringValue = localized("За выбранные даты нет связанных подписок.",
                                             "No linked subscriptions in the selected range.")
            } else {
                hint.stringValue = localized("100 % — точка окупаемости. * Частичные данные. Сравнение по связанным инструментам.",
                                             "100% is break-even. * Partial data. Comparison uses linked tools.")
            }
        case 2:
            columns = [(localized("Сервис", "Service"), 150), (localized("План", "Plan"), 110),
                       (localized("Платёж", "Fee"), 120), (localized("Эквивалент API", "API equivalent"), 138),
                       (localized("Разница", "Difference"), 120), (localized("Следующий платёж", "Next payment"), 150)]
            rows = data?.profile.subscriptions.map { plan in
                let summary = sum?.activeSubscriptions.first { $0.id == plan.id }
                return [plan.service, plan.plan, money(summary?.estimatedFee), money(summary?.equivalent.knownSubtotal),
                        money(summary?.difference), summary?.nextPayment.map { date($0) } ?? "—"]
            } ?? []
            hint.stringValue = localized("Выберите подписку для просмотра, изменения цены или даты окончания.",
                                         "Select a subscription to view it, revise its fee or set an end date.")
        case 3:
            columns = [(localized("Провайдер", "Provider"), 115), (localized("Модель", "Model"), 220),
                       (localized("Вход / 1 млн", "Input / 1M"), 105), (localized("Выход / 1 млн", "Output / 1M"), 112),
                       (localized("Кэш / 1 млн", "Cache / 1M"), 105), (localized("Источник", "Source"), 160)]
            rows = data?.prices.map { price in
                let base = price.tiers.first?.rates ?? [:]
                func rate(_ key: BillingUnit) -> String {
                    guard let priceRate = base[key.rawValue] else { return "—" }
                    let value = priceRate.amount.value * 1_000_000 / Decimal(priceRate.units)
                    return money(Money(value, currency: price.currency))
                }
                return [price.provider, price.model, rate(.input), rate(.output), rate(.cacheRead),
                        URL(string: price.source)?.host ?? price.source]
            } ?? []
            hint.stringValue = localized("Стандартные ставки. Полную историю и границы контекста хранит локальный каталог.",
                                         "Standard rates. The local catalog retains version history and context tiers.")
        default:
            let groups: [String: CostSummary]?
            let title: String
            switch grouping.indexOfSelectedItem {
            case 1: groups = sum?.byProvider; title = localized("Провайдер", "Provider")
            case 2: groups = sum?.byModel; title = localized("Модель", "Model")
            case 3: groups = sum?.byProject; title = localized("Проект", "Project")
            case 4: groups = sum?.byUTCDay; title = localized("День (UTC)", "Day (UTC)")
            default: groups = sum?.bySource; title = localized("Инструмент", "Tool")
            }
            columns = [(title, 190), (localized("События", "Events"), 125),
                       (localized("Оценка по тарифам API", "Estimated API cost"), 235),
                       (localized("Оценка неполная", "Incomplete estimates"), 170)]
            overviewRows = (groups ?? [:]).sorted { $0.key < $1.key }
            rows = overviewRows.map { key, value in
                [key.isEmpty ? "—" : key, number(Int64(value.events)), money(value.knownSubtotal), number(Int64(value.missing))]
            }
            hint.stringValue = localized("Оценка API показывает рассчитанную часть. Подтверждённые списания API: ",
                                         "The API estimate includes calculable costs. Confirmed API charges: ")
                + money(sum?.confirmedAPIKnownSubtotal)
            if (sum?.apiEstimatePartialEvents ?? 0) > 0 {
                hint.stringValue = localized(
                    "Частичная оценка Codex может включать только базовую ставку.",
                    "Partial Codex estimates may use the base rate only."
                )
                if let confirmed = sum?.confirmedAPIKnownSubtotal {
                    hint.stringValue += " · " + localized("Списания API", "API charges") + " " + money(confirmed)
                }
            }
            if let billing = sum?.importedBillingBySource["cursor"], let amount = billing.knownSubtotal {
                hint.stringValue += " · " + localized("Биллинг Cursor", "Cursor billing") + " " + money(amount)
            }
        }
        preferredWidths = columns.map(\.1)
        for column in table.tableColumns { table.removeTableColumn(column) }
        for (index, item) in columns.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
            column.headerCell = ReadableHeaderCell(textCell: item.0)
            column.title = item.0
            column.sortDescriptorPrototype = NSSortDescriptor(key: String(index), ascending: true)
            column.width = item.1
            column.minWidth = 53
            column.headerToolTip = item.0
            table.addTableColumn(column)
        }
        fitColumns()
        applyFilter()
    }

    func windowDidResize(_ notification: Notification) { fitColumns() }

    private func fitColumns() {
        let available = tableScroll.contentSize.width
        let reserved = CGFloat(max(0, preferredWidths.count - 1)) * table.intercellSpacing.width
        let ideal = preferredWidths.reduce(0, +)
        guard available > reserved, ideal > 0 else { return }
        let scale = (available - reserved - 2) / ideal
        for (index, column) in table.tableColumns.enumerated() where preferredWidths.indices.contains(index) {
            column.width = max(column.minWidth, floor(preferredWidths[index] * scale))
        }
    }

    private func applyFilter() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        visibleIndices = rows.indices.filter { index in
            guard !query.isEmpty, tabs.selectedSegment != 1 else { return true }
            let terms = query.split(whereSeparator: \.isWhitespace)
            return terms.allSatisfy { term in rows[index].contains { $0.localizedCaseInsensitiveContains(term) } }
        }
        if let sort = table.sortDescriptors.first, let key = sort.key, let column = Int(key) {
            visibleIndices.sort { left, right in
                let order = rows[left][column].localizedStandardCompare(rows[right][column])
                if order == .orderedSame { return left < right }
                return sort.ascending ? order == .orderedAscending : order == .orderedDescending
            }
        }
        filtered = visibleIndices.map { rows[$0] }
        let comparisons = data?.finance?.serviceComparisons ?? []
        let chartEntries = tabs.selectedSegment == 2 && subscriptionView.indexOfSelectedItem == 0
            ? visibleIndices.prefix(3).compactMap { comparisons.indices.contains($0) ? comparisons[$0] : nil }
            : []
        subscriptionChart.isHidden = chartEntries.isEmpty
        subscriptionChart.update(chartEntries,
                                 title: localized("Подписка и API", "Subscription and API"),
                                 apiLabel: localized("Оценка API", "API estimate"),
                                 paymentLabel: localized("Платежи", "Payments"))
        subscriptionChartHeight?.constant = subscriptionChart.preferredHeight
        table.reloadData()
        inspect.isEnabled = table.selectedRow >= 0
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        tableView.deselectAll(nil)
        applyFilter()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        inspect.isEnabled = table.selectedRow >= 0
    }

    private func editors() -> FinanceEditors? {
        guard let window else { return nil }
        return FinanceEditors(model: model, window: window, translate: localized, changed: { [weak self] in self?.reload() })
    }

    func verifyYear(folder: URL, completion: @escaping (Bool) -> Void) {
        period.selectItem(at: 3)
        lastPreset = 3
        lastPeriodIndex = 3
        guard let window else { completion(false); return }
        window.setContentSize(NSSize(width: 690, height: 505))
        NSApp.appearance = NSAppearance(named: .aqua)
        window.appearance = NSApp.appearance
        window.makeFirstResponder(nil)
        model.snapshot(range: range, compare: false) { [weak self] result in
            guard let self, case let .success(snapshot) = result, snapshot.totals.events == 502,
                  snapshot.events.count == 500, snapshot.hasMoreEvents
            else { completion(false); return }
            self.data = snapshot
            self.render()
            do { try self.capture(to: folder.appendingPathComponent("overview-light.png")) }
            catch { completion(false); return }
            if let comparisons = snapshot.finance?.serviceComparisons, !comparisons.isEmpty {
                self.tabs.selectedSegment = 2
                self.render()
                guard self.rows.map({ $0.first }) == comparisons.map({ Optional($0.service) }) else {
                    completion(false)
                    return
                }
                do {
                    try self.capture(to: folder.appendingPathComponent("subscriptions-light.png"))
                    NSApp.appearance = NSAppearance(named: .darkAqua)
                    window.appearance = NSApp.appearance
                    try self.capture(to: folder.appendingPathComponent("subscriptions-dark.png"))
                }
                catch { completion(false); return }
            }
            self.model.history(range: self.range, page: 1, search: "") { result in
                guard case let .success(page) = result, page.events.count == 2, !page.hasNext,
                      page.events.contains(where: { $0.key.recordID == "six-months" }) else { completion(false); return }
                self.tabs.selectedSegment = 1
                self.visibleHistory = page.events
                self.historyHasNext = false
                self.page = 1
                NSApp.appearance = NSAppearance(named: .darkAqua)
                window.appearance = NSApp.appearance
                self.render()
                do { try self.capture(to: folder.appendingPathComponent("history-dark.png")) }
                catch { completion(false); return }
                completion(true)
            }
        }
    }

    private func capture(to url: URL) throws {
        guard let content = window?.contentView else { throw CocoaError(.fileWriteUnknown) }
        content.layoutSubtreeIfNeeded()
        fitColumns()
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
            throw CocoaError(.fileWriteUnknown)
        }
        content.effectiveAppearance.performAsCurrentDrawingAppearance {
            content.cacheDisplay(in: content.bounds, to: bitmap)
        }
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: url)
    }

    func verifyEditorSheets(_ completion: @escaping (Bool) -> Void) {
        let forms: [() -> Void] = [addSubscription, addTariff, addRate, changeCurrency, calculateTariff, editHistoryFilter]
        func step(_ index: Int) {
            guard forms.indices.contains(index) else { completion(true); return }
            forms[index]()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let window = self?.window, let sheet = window.attachedSheet else {
                    completion(false)
                    return
                }
                window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { step(index + 1) }
            }
        }
        guard let window else { completion(false); return }
        period.selectItem(at: 4)
        let form = showDateRangeSheet(for: window)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, let sheet = window.attachedSheet, form.window === sheet,
                  let content = sheet.contentView else { completion(false); return }
            let frames = form.subviews.map(\.frame)
            let labels = form.subviews.compactMap { $0 as? NSTextField }
            let pickers = form.subviews.compactMap { $0 as? NSDatePicker }
            let laidOut = labels.count == 2 && pickers.count == 2
                && content.bounds.contains(content.convert(form.bounds, from: form))
                && frames.allSatisfy { !$0.isEmpty && form.bounds.contains($0) }
                && frames.enumerated().allSatisfy { index, frame in
                    frames.dropFirst(index + 1).allSatisfy { !frame.intersects($0) }
                }
            window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard laidOut, self.period.indexOfSelectedItem == self.lastPeriodIndex else {
                    completion(false)
                    return
                }
                step(0)
            }
        }
    }

    func calculateTariff() {
        guard let data else { return }
        editors()?.calculator(data.history, engine: data.calculator)
    }

    func addSubscription() { editors()?.subscription(currency: data?.currency ?? "USD") }
    func addTariff() { editors()?.tariff() }
    func addRate() { editors()?.exchange() }
    func changeCurrency() { editors()?.reportingCurrency(data?.currency ?? "USD") }

    @objc private func inspectRow() {
        let selection = table.selectedRow
        guard let data, visibleIndices.indices.contains(selection) else { return }
        let index = visibleIndices[selection]
        switch tabs.selectedSegment {
        case 1:
            guard usageRows.indices.contains(index) else { return }
            let event = usageRows[index]
            let estimate = data.calculator.estimate(event)
            let tokens = event.tokens
            var lines = [
                localized("Дата и время", "Date and time") + " · " + date(event.timestampMilliseconds),
                localized("Источник", "Source") + " · " + event.key.source,
                localized("Модель", "Model") + " · " + (event.model ?? "—"),
                localized("Режим оплаты", "Funding") + " · " + localizedFunding(event.funding),
                localized("Обычный вход", "Uncached input") + " · " + number(tokens.uncachedInput),
                localized("Выход", "Output") + " · " + number(tokens.output),
                localized("Рассуждения входят в выход", "Reasoning included in output") + " · " + number(tokens.reasoning),
                localized("Чтение кэша", "Cache read") + " · " + number(tokens.cacheRead),
                localized("Запись кэша", "Cache write") + " · " + number(tokens.cacheWrite),
                localized("Известный эквивалент API", "Known API equivalent") + " · " + money(estimate.knownSubtotal)
            ]
            if let reported = tokens.reportedInput {
                lines.append(localized("Вход по журналу, кэш не отделён", "Reported input, cache overlap unknown")
                             + " · " + number(reported))
            }
            if let billed = event.billingAmount {
                lines.append(localized("Сумма из выгрузки биллинга", "Amount from billing export") + " · " + money(billed))
            }
            lines += estimate.lines.map { $0.unit.rawValue + " · " + number($0.quantity) + " · " + money($0.charge) }
            if event.funding == .local {
                lines.append(localized("Локальная модель. Стоимость API не применяется.",
                                       "Local model. API pricing does not apply."))
            } else if !estimate.missing.isEmpty {
                let reasons = estimate.missing.map { reason in
                    switch reason {
                    case "context": return localized("Неизвестен размер контекста запросов", "Request context size unavailable")
                    case "tariff": return localized("Нет тарифа для модели на дату события", "No tariff for this model on the event date")
                    default: return reason
                    }
                }
                lines.append(localized("Нет полной оценки", "Missing full estimate") + " · " + reasons.joined(separator: ", "))
            }
            showDetails(localized("Расчёт события", "Event cost"), lines: lines)
        case 2 where subscriptionView.indexOfSelectedItem == 0:
            let entries = data.finance?.serviceComparisons ?? []
            guard entries.indices.contains(index) else { return }
            let entry = entries[index]
            showDetails(entry.service, lines: [
                localized("Источники", "Sources") + " · " + entry.sources.joined(separator: ", "),
                localized("Платежи за период", "Payments in range") + " · " + money(entry.payments.knownSubtotal),
                localized("Известный эквивалент API", "Known API equivalent") + " · " + money(entry.apiEstimate),
                localized("Разница: API минус платежи", "Difference: API minus payments") + " · " + money(entry.difference),
                localized("Окупаемость: API ÷ платежи", "Break-even: API ÷ payments") + " · " + percentage(entry.ratio?.value),
                localized("События с неполной оценкой", "Events with incomplete estimates") + " · " + number(Int64(entry.incompleteEvents)),
                localized("Платежи без цены или курса", "Payments missing a fee or rate") + " · " + number(Int64(entry.payments.missingRates)),
                entry.hasSharedSources ? localized("Общие инструменты исключены из сравнения.", "Shared tools were excluded from comparison.") : "",
                localized("Включены подписочные события и события с неизвестным способом оплаты.",
                          "Includes subscription events and events with unknown funding.")
            ].filter { !$0.isEmpty })
        case 2:
            guard data.profile.subscriptions.indices.contains(index) else { return }
            let plan = data.profile.subscriptions[index]
            let summary = data.finance?.activeSubscriptions.first { $0.id == plan.id }
            var lines = [localized("Начало", "Start") + " · " + date(plan.start),
                         localized("Окончание", "End") + " · " + (plan.end.map { date($0) } ?? "—"),
                         localized("Источники", "Sources") + " · " + plan.sources.joined(separator: ", "),
                         localized("Прогноз до платежа", "Projected API equivalent") + " · " + money(summary?.projectedEquivalent),
                         localized("Переломная сумма", "Break-even amount") + " · " + money(summary?.breakEvenEquivalent),
                         localized("История цены", "Payment history")]
            lines += plan.prices.sorted { $0.effectiveAt > $1.effectiveAt }.map { date($0.effectiveAt) + " · " + money($0.price) }
            showDetails(plan.service + " · " + plan.plan, lines: lines, edit: { [weak self] in
                self?.editors()?.subscription(plan, currency: data.currency)
            }, stop: { [weak self] in self?.editors()?.stop(plan) })
        case 3:
            guard data.prices.indices.contains(index) else { return }
            let price = data.prices[index]
            let versions = data.history.filter { $0.provider == price.provider && $0.model == price.model }
                .sorted { $0.effectiveAt > $1.effectiveAt }
            var lines: [String] = []
            for version in versions {
                lines.append(date(version.effectiveAt) + " · " + version.currency + " · " + version.source)
                for tier in version.tiers {
                    let rates = tier.rates.sorted { $0.key < $1.key }.map { key, rate in
                        key + " " + money(Money(rate.amount.value, currency: version.currency)) + " / " + number(rate.units)
                    }
                    lines.append("≥ " + number(tier.minimumInput) + " · " + rates.joined(separator: " · "))
                }
                lines.append("")
            }
            showDetails(price.provider + " · " + price.model, lines: lines,
                        edit: { [weak self] in self?.editors()?.tariff(price) })
        default:
            guard overviewRows.indices.contains(index) else { return }
            let (source, summary) = overviewRows[index]
            showDetails(source, lines: [
                localized("События", "Events") + " · " + number(Int64(summary.events)),
                localized("Известный эквивалент API", "Known API equivalent") + " · " + money(summary.knownSubtotal),
                localized("Экономия на кэше", "Cache savings") + " · " + money(summary.knownCacheSavings),
                localized("Частичная оценка", "Partial estimate") + " · " + number(Int64(summary.partiallyEstimated ?? 0)),
                localized("Без оценки", "Without estimate") + " · " + number(Int64(summary.missing - (summary.partiallyEstimated ?? 0))),
                localized("С неполными или расчётными данными", "Partial or estimated evidence") + " · " + number(Int64(summary.partialEvidence))
            ])
        }
    }

    private func showDetails(_ title: String, lines: [String], edit: (() -> Void)? = nil, stop: (() -> Void)? = nil) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 495, height: 225))
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.font = .systemFont(ofSize: 13)
        text.textContainerInset = NSSize(width: 8, height: 7)
        text.string = lines.joined(separator: "\n")
        text.autoresizingMask = [.width]
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.addButton(withTitle: localized("Закрыть", "Close"))
        if edit != nil { alert.addButton(withTitle: localized("Изменить…", "Edit…")) }
        if stop != nil { alert.addButton(withTitle: localized("Завершить…", "End…")) }
        alert.beginSheetModal(for: window) { answer in
            if answer == .alertSecondButtonReturn { DispatchQueue.main.async { edit?() } }
            if answer == .alertThirdButtonReturn { DispatchQueue.main.async { stop?() } }
        }
    }

    private func date(_ milliseconds: Int64) -> String {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000).formatted(date: .abbreviated, time: .shortened)
    }

    private func localizedFunding(_ value: Funding) -> String {
        switch value {
        case .subscription: return localized("Подписка", "Subscription")
        case .api: return "API"
        case .free: return localized("Бесплатно", "Free")
        case .local: return localized("Локально", "Local")
        case .unknown: return localized("Неизвестно", "Unknown")
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, let index = Int(column.identifier.rawValue),
              filtered.indices.contains(row), filtered[row].indices.contains(index) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("cell")
        let view = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField
            ?? NSTextField(labelWithString: "")
        view.identifier = identifier
        view.lineBreakMode = .byTruncatingTail
        view.stringValue = filtered[row][index]
        view.toolTip = view.stringValue
        return view
    }
}
