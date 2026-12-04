import AppKit
import TokenStatsCore

func drawDashboardCard(_ bounds: NSRect) {
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 13, yRadius: 13)
    NSColor.labelColor.withAlphaComponent(0.035).setFill()
    path.fill()
    NSColor.labelColor.withAlphaComponent(0.14).setStroke()
    path.stroke()
}

final class MetricCard: NSStackView {
    override func draw(_ dirtyRect: NSRect) {
        drawDashboardCard(bounds)
        super.draw(dirtyRect)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class SubscriptionChart: NSView {
    private var entries: [ServiceComparison] = []
    private var title = ""
    private var apiLabel = ""
    private var paymentLabel = ""
    private let apiColor = NSColor.systemBlue
    private let paymentColor = NSColor.systemTeal

    func update(_ comparisons: [ServiceComparison], title: String, apiLabel: String, paymentLabel: String) {
        entries = Array(comparisons.prefix(3))
        self.title = title
        self.apiLabel = apiLabel
        self.paymentLabel = paymentLabel
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
        setAccessibilityValue(entries.map {
            "\($0.service). \(apiLabel) \(money($0.apiEstimate)). \(paymentLabel) \(money($0.payments.knownSubtotal))."
        }.joined(separator: " "))
        needsDisplay = true
    }

    var preferredHeight: CGFloat { 46 + CGFloat(entries.count) * 28 }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !entries.isEmpty else { return }
        drawDashboardCard(bounds)
        let inset: CGFloat = 16
        let headerY = bounds.maxY - 30
        let muted = NSColor.secondaryLabelColor
        let legendFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let apiWidth = legendWidth(apiLabel, font: legendFont)
        let feeWidth = legendWidth(paymentLabel, font: legendFont)
        let legendX = bounds.maxX - inset - apiWidth - feeWidth - 14
        drawText(title, in: NSRect(x: inset, y: headerY, width: max(0, legendX - 2 * inset), height: 18),
                 font: .systemFont(ofSize: 13, weight: .semibold), color: .labelColor)
        drawLegend(apiLabel, color: apiColor, x: legendX, y: headerY, width: apiWidth, font: legendFont)
        drawLegend(paymentLabel, color: paymentColor, x: legendX + apiWidth + 14, y: headerY,
                   width: feeWidth, font: legendFont)

        let scale = entries.reduce(0.0) {
            max($0, amount($1.apiEstimate), amount($1.payments.knownSubtotal))
        }
        let start = min(138, bounds.width * 0.24)
        let trackWidth = max(0, bounds.width - start - 118)
        for (index, entry) in entries.enumerated() {
            let y = headerY - 26 - CGFloat(index) * 28
            drawText(entry.service, in: NSRect(x: inset, y: y, width: max(0, start - inset - 8), height: 17),
                     font: .systemFont(ofSize: 12, weight: .medium), color: .labelColor)
            drawBar(amount(entry.apiEstimate), scale: scale, tint: apiColor, x: start, y: y + 9, width: trackWidth)
            drawBar(amount(entry.payments.knownSubtotal), scale: scale, tint: paymentColor,
                    x: start, y: y + 1, width: trackWidth)
            let partial = entry.incompleteEvents > 0 && entry.ratio != nil
            let ratio = percentage(entry.ratio?.value) + (partial ? " *" : "")
            drawText(ratio, in: NSRect(x: bounds.maxX - 105, y: y, width: 89, height: 17),
                     font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold), color: muted, alignment: .right)
        }
    }

    private func amount(_ value: Money?) -> Double {
        value.map { NSDecimalNumber(decimal: $0.amount.value).doubleValue } ?? 0
    }

    private func drawBar(_ amount: Double, scale: Double, tint: NSColor, x: CGFloat, y: CGFloat, width: CGFloat) {
        NSColor.tertiaryLabelColor.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: 5), xRadius: 2.5, yRadius: 2.5).fill()
        guard amount > 0, scale > 0 else { return }
        let length = width * CGFloat(amount / scale)
        tint.setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: length, height: 5), xRadius: 2.5, yRadius: 2.5).fill()
    }

    private func legendWidth(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width) + 13
    }

    private func drawLegend(_ text: String, color: NSColor, x: CGFloat, y: CGFloat, width: CGFloat, font: NSFont) {
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: x, y: y + 5, width: 7, height: 7)).fill()
        drawText(text, in: NSRect(x: x + 13, y: y, width: width - 13, height: 17),
                 font: font, color: .secondaryLabelColor)
    }

    private func drawText(_ text: String, in rect: NSRect, font: NSFont, color: NSColor,
                          alignment: NSTextAlignment = .left) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }
}
