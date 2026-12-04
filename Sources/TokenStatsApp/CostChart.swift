import AppKit
import TokenStatsCore

final class CostChart: NSView {
    private var values: [(day: Date, money: Money)] = []
    private var interval: (from: Int64, until: Int64)?
    private var label = ""
    private var feeLabel = ""
    private var fee: Money?

    func update(report: FinanceReport?, label: String, feeLabel: String) {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withFullDate]
        format.timeZone = TimeZone(secondsFromGMT: 0)
        values = (report?.byUTCDay ?? [:]).sorted { $0.key < $1.key }.compactMap { key, summary in
            guard let day = format.date(from: key), let money = summary.knownSubtotal else { return nil }
            return (day, money)
        }
        interval = report.map { ($0.window.start, $0.window.end) }
        self.label = label
        self.feeLabel = feeLabel
        let payments = report?.subscriptionPayments
        fee = payments?.missingRates == 0 ? payments?.knownSubtotal : nil
        setAccessibilityLabel(label)
        needsDisplay = true
    }

    var hasValues: Bool { !values.isEmpty }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !values.isEmpty, let interval, interval.until > interval.from else { return }
        drawDashboardCard(bounds)
        let inset: CGFloat = 15
        let terminal = values.reduce(Decimal.zero) { $0 + $1.money.amount.value }
        let title: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor
        ]
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(string: label,
                                      attributes: title.merging([.paragraphStyle: style]) { _, new in new })
        text.draw(in: NSRect(x: inset, y: bounds.maxY - 24, width: max(0, bounds.width - inset * 2), height: 17))

        let from = Date(timeIntervalSince1970: Double(interval.from) / 1000)
        let through = Date(timeIntervalSince1970: Double(interval.until - 1) / 1000)
        let dates = from.formatted(date: .numeric, time: .omitted)
            + " – " + through.formatted(date: .numeric, time: .omitted)
        let range = NSAttributedString(string: dates, attributes: title)
        let rangeWidth = ceil(range.size().width)
        range.draw(in: NSRect(x: max(0, bounds.width - rangeWidth - inset), y: 6, width: rangeWidth, height: 17))

        let graph = NSRect(x: inset, y: 29, width: max(1, bounds.width - inset * 2), height: max(1, bounds.height - 57))
        NSColor.separatorColor.setStroke()
        for level in 0...2 {
            let y = graph.minY + graph.height * CGFloat(level) / 2
            let guide = NSBezierPath()
            guide.move(to: NSPoint(x: graph.minX, y: y))
            guide.line(to: NSPoint(x: graph.maxX, y: y))
            guide.lineWidth = 0.6
            guide.stroke()
        }

        let total = NSDecimalNumber(decimal: terminal).doubleValue
        let feeValue = fee.map { NSDecimalNumber(decimal: $0.amount.value).doubleValue }
        let scale = max(total, feeValue ?? 0)
        if let fee, let feeValue, scale > 0 {
            let rule = NSBezierPath()
            let y = graph.minY + graph.height * CGFloat(feeValue / scale)
            rule.move(to: NSPoint(x: graph.minX, y: y))
            rule.line(to: NSPoint(x: graph.maxX, y: y))
            rule.setLineDash([4, 3], count: 2, phase: 0)
            NSColor.secondaryLabelColor.setStroke()
            rule.stroke()
            NSAttributedString(string: feeLabel + " · " + money(fee), attributes: title)
                .draw(in: NSRect(x: inset, y: 6, width: max(0, bounds.width - rangeWidth - inset * 3), height: 17))
        }

        let line = NSBezierPath()
        line.lineWidth = 2
        line.lineJoinStyle = .round
        line.move(to: NSPoint(x: graph.minX, y: graph.minY))
        var accumulated: Double = 0
        for item in values {
            let midnight = milliseconds(item.day)
            let dayEnd = min(interval.until, midnight + 86_400_000)
            let progress = min(1, max(0, Double(dayEnd - interval.from) / Double(interval.until - interval.from)))
            let x = graph.minX + graph.width * CGFloat(progress)
            let before = graph.minY + graph.height * (scale > 0 ? CGFloat(accumulated / scale) : 0)
            accumulated += NSDecimalNumber(decimal: item.money.amount.value).doubleValue
            let after = graph.minY + graph.height * (scale > 0 ? CGFloat(accumulated / scale) : 0)
            line.line(to: NSPoint(x: x, y: before))
            line.line(to: NSPoint(x: x, y: after))
        }
        let endY = graph.minY + graph.height * (scale > 0 ? CGFloat(accumulated / scale) : 0)
        line.line(to: NSPoint(x: graph.maxX, y: endY))
        if let area = line.copy() as? NSBezierPath {
            area.line(to: NSPoint(x: graph.maxX, y: graph.minY))
            area.close()
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            area.fill()
        }
        NSColor.controlAccentColor.setStroke()
        line.stroke()
    }
}
