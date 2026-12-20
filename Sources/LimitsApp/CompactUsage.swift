import AppKit
import LimitsCore

struct CompactUsage {
    let name: String
    let symbol: String
    /// Provider colour for the menu bar icon.
    let tint: NSColor
    let value: String
    let reset: String
    let help: String
    let dualWindow: Bool
    /// Account number when several accounts of one provider are shown.
    var badge: String?

    init(
        account: AccountState, badge: String?, groupID: String?, interval: TimeInterval,
        now: Date = Date()
    ) {
        self.init(
            state: account.state, provider: account.provider, groupID: groupID,
            interval: interval, now: now, title: account.name)
        self.badge = badge
    }

    init(
        state: ProviderState, provider: AccountProvider = .codex, groupID: String? = nil,
        interval: TimeInterval, now: Date = Date(), title: String? = nil
    ) {
        let providerTitle = provider.title
        if let title, title != providerTitle {
            name = "\(providerTitle) · \(title)"
        } else {
            name = providerTitle
        }
        switch provider {
        case .claude:
            symbol = "asterisk"
            tint = NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)
        case .codex:
            symbol = "terminal"
            tint = .systemGreen
        case .antigravity:
            symbol = "sparkles"
            tint = .systemBlue
        }
        let isDual: Bool
        let windows: [UsageWindow?]
        switch provider {
        case .claude:
            let standard = state.snapshot?.groups.first { $0.id == "claude" }?.windows ?? []
            let noFiveHour =
                state.snapshot != nil && !standard.contains { $0.id == "five_hour" }
            if state.snapshot?.hidesFiveHour == true || noFiveHour {
                // Max 20x (or a plan without a five-hour window): show only the week.
                isDual = false
                windows = [standard.first { $0.id == "seven_day" }]
            } else {
                isDual = true
                // Keep both positions even when a period is missing or awaiting fresh data.
                windows = ["five_hour", "seven_day"].map { id in standard.first { $0.id == id } }
            }
        case .antigravity:
            isDual = true
            let group =
                state.snapshot?.groups.first { $0.id == groupID } ?? state.snapshot?.groups.first
            let pool = group?.windows ?? []
            windows = ["five_hour", "seven_day"].map { id in pool.first { $0.id == id } }
        case .codex:
            let group =
                state.snapshot?.groups.first { $0.id == groupID } ?? state.snapshot?.groups.first
            let pool = group?.windows ?? []
            if let fiveHour = pool.first(where: { $0.durationMinutes == 300 }),
                let weekly = pool.first(where: { $0.durationMinutes == 10080 })
            {
                isDual = true
                windows = [fiveHour, weekly]
            } else {
                isDual = false
                windows = [
                    state.snapshot?.headline(groupID: groupID, at: now) ?? group?.windows.first
                ]
            }
        }
        dualWindow = isDual
        if state.snapshot == nil {
            value = state.loading ? "…" : "—"
            reset = "—"
        } else {
            let percentages = windows.map { window -> String in
                guard let window else { return "—" }
                return window.isExpired(at: now)
                    ? "…" : window.percentageText.replacingOccurrences(of: "%", with: "")
            }
            let hasPercentage = windows.contains { $0.map { !$0.isExpired(at: now) } ?? false }
            value =
                percentages.joined(separator: "/") + (hasPercentage ? "%" : "")
                + (state.stale(interval: interval) ? "·" : "")
            reset = windows.map { window in
                guard let date = window?.resetsAt else { return "—" }
                return date <= now ? "…" : Self.remainingTime(date.timeIntervalSince(now))
            }.joined(separator: "/")
        }
        var details = windows.enumerated().map { index, window -> String in
            let period = window?.title ?? (isDual ? (index == 0 ? "5 ч" : "Неделя") : "Лимит")
            guard let window else { return "\(period): нет данных" }
            if window.isExpired(at: now) { return "\(period): ждём обновления после сброса" }
            let reset =
                window.resetsAt.map { " · сброс через \(countdown($0.timeIntervalSince(now)))" }
                ?? ""
            return "\(period): осталось \(window.percentageText)\(reset)"
        }
        if let message = state.message { details.append(message) }
        help = name + "\n" + details.joined(separator: "\n")
    }

    private static func remainingTime(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int(ceil(seconds / 60)))
        if minutes >= 1440 { return "\(minutes / 1440)д \((minutes % 1440) / 60)ч" }
        if minutes >= 60 { return "\(minutes / 60)ч \(minutes % 60)м" }
        return "\(minutes)м"
    }
}

enum MenuBarImage {
    static func make(_ summaries: [CompactUsage]) -> NSImage {
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let timerFont = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular)
        // Non-template image: dynamic label colours resolve against the menu bar appearance
        // at draw time, while provider icons keep their own colours.
        let valueAttributes: [NSAttributedString.Key: Any] = [
            .font: valueFont, .foregroundColor: NSColor.labelColor,
        ]
        let timerAttributes: [NSAttributedString.Key: Any] = [
            .font: timerFont, .foregroundColor: NSColor.labelColor,
        ]
        let badgeFont = NSFont.systemFont(ofSize: 7, weight: .bold)
        if summaries.isEmpty {
            let symbol =
                NSImage(
                    systemSymbolName: "gauge.with.dots.needle.33percent",
                    accessibilityDescription: "Limits")
                ?? NSImage()
            symbol.isTemplate = true
            return symbol
        }
        let widths = summaries.map { summary in
            ceil(
                max(
                    (summary.value as NSString).size(withAttributes: valueAttributes).width,
                    (summary.reset as NSString).size(withAttributes: timerAttributes).width + 10))
                + 21
        }
        let size = NSSize(
            width: widths.reduce(0, +) + CGFloat(max(0, summaries.count - 1)) * 13, height: 22)
        let image = NSImage(size: size, flipped: false) { _ in
            var x: CGFloat = 0
            for (index, summary) in summaries.enumerated() {
                let symbol = NSImage(
                    systemSymbolName: summary.symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(paletteColors: [summary.tint]))
                if let badge = summary.badge {
                    // Smaller icon with the account number underneath.
                    symbol?.draw(in: NSRect(x: x + 2, y: 9, width: 12, height: 12))
                    let badgeAttributes: [NSAttributedString.Key: Any] = [
                        .font: badgeFont, .foregroundColor: summary.tint,
                    ]
                    let badgeSize = (badge as NSString).size(withAttributes: badgeAttributes)
                    (badge as NSString).draw(
                        at: NSPoint(x: x + 8 - badgeSize.width / 2, y: 0),
                        withAttributes: badgeAttributes)
                } else {
                    symbol?.draw(in: NSRect(x: x, y: 4, width: 15, height: 15))
                }
                (summary.value as NSString).draw(
                    at: NSPoint(x: x + 21, y: 10), withAttributes: valueAttributes)
                let clock = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(paletteColors: [NSColor.labelColor]))
                clock?.draw(in: NSRect(x: x + 21, y: 1, width: 7, height: 7))
                (summary.reset as NSString).draw(
                    at: NSPoint(x: x + 31, y: 0), withAttributes: timerAttributes)
                x += widths[index] + 13
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}
