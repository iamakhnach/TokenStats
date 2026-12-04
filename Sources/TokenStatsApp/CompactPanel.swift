import AppKit

final class CompactPanel: NSViewController {
    private let width: CGFloat = 356

    func update(
        today: String, tokenTitle: String, tokens: String, eventLabel: String,
        api: String, apiLabel: String, coverage: String?,
        plans: [(name: String, summary: String, difference: String?)],
        status: String, statusIcon: String, statusColor: NSColor, catalog: String,
        updateTitle: String?, openTitle: String, importTitle: String, pricesTitle: String,
        settingsTitle: String, quitTitle: String, target: NSObject,
        open: Selector, scan: Selector, refresh: Selector, settings: Selector, quit: Selector, update: Selector
    ) {
        let version = label(AppUpdates.version, size: 11, color: .secondaryLabelColor)
        let header = NSStackView(views: [
            icon("chart.bar.xaxis", color: .controlAccentColor, size: 17),
            label("TokenStats", size: 16, weight: .semibold),
            NSView(), version
        ])
        header.spacing = 8
        header.alignment = .centerY

        let metrics = MetricCard()
        metrics.orientation = .vertical
        metrics.alignment = .leading
        metrics.spacing = 7
        metrics.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        metrics.addArrangedSubview(label(today, size: 12, weight: .semibold, color: .secondaryLabelColor))
        let values = NSStackView(views: [
            metric("square.stack.3d.up", color: .systemPurple, title: tokenTitle, value: tokens, note: eventLabel),
            metric("chart.line.uptrend.xyaxis", color: .systemBlue, title: apiLabel, value: api, note: coverage)
        ])
        values.spacing = 14
        values.alignment = .top
        values.distribution = .fillEqually
        metrics.addArrangedSubview(values)
        values.widthAnchor.constraint(equalTo: metrics.widthAnchor, constant: -24).isActive = true

        let layout = NSStackView()
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 11
        layout.edgeInsets = NSEdgeInsets(top: 15, left: 15, bottom: 14, right: 15)
        layout.translatesAutoresizingMaskIntoConstraints = false
        let body = NSView()
        body.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.topAnchor.constraint(equalTo: body.topAnchor),
            layout.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            layout.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            layout.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            layout.widthAnchor.constraint(equalToConstant: width)
        ])

        func add(_ element: NSView) {
            layout.addArrangedSubview(element)
            element.widthAnchor.constraint(equalTo: layout.widthAnchor, constant: -30).isActive = true
        }

        add(header)
        add(metrics)
        if !plans.isEmpty {
            let cards = NSStackView()
            cards.orientation = .vertical
            cards.alignment = .leading
            cards.spacing = 8
            for plan in plans {
                let text = NSStackView(views: [
                    label(plan.name, size: 12, weight: .semibold),
                    label(plan.summary, size: 11, color: .secondaryLabelColor)
                ])
                if let difference = plan.difference {
                    text.addArrangedSubview(label(difference, size: 11))
                }
                text.orientation = .vertical
                text.alignment = .leading
                text.spacing = 3
                let row = NSStackView(views: [icon("creditcard", color: .systemTeal, size: 13), text])
                row.alignment = .top
                row.spacing = 8
                cards.addArrangedSubview(row)
            }
            if cards.fittingSize.height > 124 {
                let scroll = NSScrollView()
                scroll.hasVerticalScroller = true
                scroll.drawsBackground = false
                scroll.borderType = .noBorder
                scroll.documentView = cards
                cards.frame = NSRect(origin: .zero, size: cards.fittingSize)
                scroll.heightAnchor.constraint(equalToConstant: 124).isActive = true
                // Start at the first subscription in this non-flipped document view.
                scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, cards.frame.height - 124)))
                add(scroll)
            } else {
                add(cards)
            }
        }

        let health = NSStackView(views: [
            icon(statusIcon, color: statusColor, size: 12), label(status, size: 12, weight: .medium)
        ])
        health.spacing = 6
        health.alignment = .centerY
        let statusGroup = NSStackView(views: [health, label(catalog, size: 11, color: .secondaryLabelColor)])
        statusGroup.orientation = .vertical
        statusGroup.alignment = .leading
        statusGroup.spacing = 4
        add(statusGroup)

        let primary = button(openTitle, symbol: "macwindow", target: target, action: open)
        primary.bezelStyle = .rounded
        primary.keyEquivalent = "\r"
        add(primary)
        if let updateTitle {
            add(button(updateTitle, symbol: "arrow.down.circle", target: target, action: update))
        }

        let actions = NSStackView(views: [
            button(importTitle, symbol: "arrow.down.to.line", target: target, action: scan),
            button(pricesTitle, symbol: "arrow.clockwise", target: target, action: refresh)
        ])
        actions.distribution = .fillEqually
        actions.spacing = 7
        add(actions)
        let options = NSStackView(views: [
            button(settingsTitle, symbol: "gearshape", target: target, action: settings),
            NSView(),
            button(quitTitle, symbol: "power", target: target, action: quit)
        ])
        options.spacing = 7
        add(options)

        let height = ceil(layout.fittingSize.height)
        body.frame = NSRect(x: 0, y: 0, width: width, height: height)
        body.layoutSubtreeIfNeeded()
        preferredContentSize = body.frame.size
        view = body
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                       color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.toolTip = text
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    private func icon(_ symbol: String, color: NSColor, size: CGFloat) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = .init(pointSize: size, weight: .semibold)
        view.contentTintColor = color
        return view
    }

    private func metric(_ symbol: String, color: NSColor, title: String, value: String, note: String?) -> NSView {
        let heading = NSStackView(views: [icon(symbol, color: color, size: 12), label(title, size: 11)])
        heading.alignment = .centerY
        heading.spacing = 5
        let number = label(value, size: 17, weight: .semibold)
        number.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        let group = NSStackView(views: [heading, number])
        if let note, !note.isEmpty { group.addArrangedSubview(label(note, size: 10, color: .secondaryLabelColor)) }
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 4
        return group
    }

    private func button(_ title: String, symbol: String, target: NSObject, action: Selector) -> NSButton {
        let control = NSButton(title: title, target: target, action: action)
        control.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        control.imagePosition = .imageLeading
        control.bezelStyle = .rounded
        control.toolTip = title
        return control
    }
}
