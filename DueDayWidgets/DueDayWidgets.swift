import WidgetKit
import SwiftUI
import UIKit

// MARK: - Timeline

struct BillsEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

/// One entry now and one at each of the next seven midnights, so "Due tomorrow" turns into
/// "Due today" without the app opening. The app reloads the timeline whenever bills change.
struct BillsProvider: TimelineProvider {
    func placeholder(in context: Context) -> BillsEntry {
        BillsEntry(date: .now, snapshot: .preview)
    }

    func getSnapshot(in context: Context, completion: @escaping (BillsEntry) -> Void) {
        let stored = WidgetSnapshot.load()
        completion(BillsEntry(date: .now, snapshot: context.isPreview && stored.items.isEmpty ? .preview : stored))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BillsEntry>) -> Void) {
        let snapshot = WidgetSnapshot.load()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        var entries = [BillsEntry(date: .now, snapshot: snapshot)]
        for offset in 1...7 {
            if let day = calendar.date(byAdding: .day, value: offset, to: today) {
                entries.append(BillsEntry(date: day, snapshot: snapshot))
            }
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

// MARK: - Widget

struct UpcomingBillsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.upcomingKind, provider: BillsProvider()) { entry in
            UpcomingBillsView(entry: entry)
                .containerBackground(for: .widget) { WidgetColors.background }
        }
        .configurationDisplayName("Upcoming bills")
        .description("See what's due next and what's overdue.")
        .supportedFamilies([
            .systemSmall, .systemMedium, .systemLarge,
            .accessoryCircular, .accessoryRectangular, .accessoryInline
        ])
    }
}

@main
struct DueDayWidgetBundle: WidgetBundle {
    var body: some Widget {
        UpcomingBillsWidget()
    }
}

// MARK: - Views

struct UpcomingBillsView: View {
    let entry: BillsEntry
    @Environment(\.widgetFamily) private var family

    private var items: [WidgetSnapshot.Item] { entry.snapshot.items }

    var body: some View {
        switch family {
        case .accessoryInline: inline
        case .accessoryCircular: circular
        case .accessoryRectangular: rectangular
        case .systemSmall: small
        case .systemLarge: list(rows: 6)
        default: list(rows: 3)
        }
    }

    // MARK: Lock Screen

    private var inline: some View {
        Group {
            if let next = items.first {
                Label(
                    "\(next.name) · \(WidgetSnapshot.dueText(for: next, from: entry.date).lowercased())",
                    systemImage: next.symbol
                )
            } else {
                Label("No bills due", systemImage: "checkmark.circle")
            }
        }
    }

    /// How many bills are due in the next 7 days, overdue included.
    private var circular: some View {
        let week = items.filter { WidgetSnapshot.daysUntil($0.dueDate, from: entry.date) <= 7 }
        let overdue = week.contains { WidgetSnapshot.daysUntil($0.dueDate, from: entry.date) < 0 }
        return ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                Image(systemName: overdue ? "exclamationmark.circle.fill" : "calendar")
                    .font(.caption)
                Text("\(week.count)")
                    .font(.system(.title2, design: .rounded, weight: .bold))
                    .contentTransition(.numericText())
                Text("due")
                    .font(.caption2)
            }
        }
        .widgetAccentable()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(week.count) bills due this week"))
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let next = items.first {
                Label(next.name, systemImage: next.symbol)
                    .font(.headline)
                    .widgetAccentable()
                    .lineLimit(1)
                Text(entry.snapshot.amountText(for: next))
                    .font(.body.weight(.semibold))
                    .privacySensitive()
                    .lineLimit(1)
                Text(WidgetSnapshot.dueText(for: next, from: entry.date))
                    .font(.caption)
                    .lineLimit(1)
            } else {
                Label("DueDay", systemImage: "checkmark.circle")
                    .font(.headline)
                    .widgetAccentable()
                Text("No bills due")
                    .font(.body)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Home Screen

    private var small: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let next = items.first {
                HStack {
                    BillIcon(item: next, size: 30)
                    Spacer()
                    if items.count > 1 {
                        Text("+\(items.count - 1)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(WidgetColors.muted)
                    }
                }
                Spacer(minLength: 0)
                Text(next.name)
                    .font(.system(.headline, weight: .bold))
                    .foregroundStyle(WidgetColors.ink)
                    .lineLimit(2)
                Text(entry.snapshot.amountText(for: next))
                    .font(.system(.title3, design: .rounded, weight: .semibold))
                    .foregroundStyle(WidgetColors.ink)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .privacySensitive()
                DueChip(item: next, date: entry.date)
            } else {
                allPaid
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func list(rows: Int) -> some View {
        VStack(alignment: .leading, spacing: rows > 3 ? 10 : 7) {
            HStack(alignment: .firstTextBaseline) {
                Text("DUEDAY")
                    .font(.system(.caption, design: .default, weight: .bold).width(.condensed))
                    .tracking(2)
                    .foregroundStyle(WidgetColors.muted)
                Spacer()
                if let week = Calendar.current.date(byAdding: .day, value: 7, to: entry.date) {
                    let total = entry.snapshot.total(dueBy: week)
                    if total > 0 {
                        Text("\(total.formatted(.currency(code: entry.snapshot.currencyCode))) this week")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(WidgetColors.ink)
                            .privacySensitive()
                    }
                }
            }
            if items.isEmpty {
                allPaid
            } else {
                ForEach(items.prefix(rows)) { item in
                    BillRow(item: item, date: entry.date, amount: entry.snapshot.amountText(for: item))
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var allPaid: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title)
                .foregroundStyle(WidgetColors.paid)
            Text("You're all caught up")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WidgetColors.ink)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct BillRow: View {
    let item: WidgetSnapshot.Item
    let date: Date
    let amount: String

    var body: some View {
        HStack(spacing: 10) {
            BillIcon(item: item, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WidgetColors.ink)
                    .lineLimit(1)
                Text(WidgetSnapshot.dueText(for: item, from: date))
                    .font(.caption)
                    .foregroundStyle(DueChip.color(for: item, date: date))
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(amount)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(item.amount == nil ? WidgetColors.muted : WidgetColors.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .privacySensitive()
        }
    }
}

private struct BillIcon: View {
    let item: WidgetSnapshot.Item
    let size: CGFloat

    var body: some View {
        let color = item.colorHex.map(WidgetColors.color(hex:)) ?? WidgetColors.muted
        Image(systemName: item.symbol)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.16), in: .rect(cornerRadius: size * 0.27))
    }
}

private struct DueChip: View {
    let item: WidgetSnapshot.Item
    let date: Date

    static func color(for item: WidgetSnapshot.Item, date: Date) -> Color {
        let days = WidgetSnapshot.daysUntil(item.dueDate, from: date)
        if days <= 0 { return WidgetColors.urgent }
        if days <= 3 { return WidgetColors.soon }
        return WidgetColors.muted
    }

    var body: some View {
        Text(WidgetSnapshot.dueText(for: item, from: date))
            .font(.caption.weight(.semibold))
            .foregroundStyle(Self.color(for: item, date: date))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

// MARK: - Colours

/// The app's palette, repeated here because the widget is a separate program.
enum WidgetColors {
    static let background = dynamic(light: 0xF8F6F2, dark: 0x141311)
    static let ink = dynamic(light: 0x1B1A17, dark: 0xF7F3EC)
    static let muted = dynamic(light: 0x6B6960, dark: 0xB8B3A8)
    static let paid = dynamic(light: 0x2E7D4F, dark: 0x7FE0A8)
    static let urgent = dynamic(light: 0xD32F2F, dark: 0xFF8A80)
    static let soon = dynamic(light: 0xE8590C, dark: 0xFFA066)

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? uiColor(dark) : uiColor(light) })
    }

    /// A stored "C4472F"-style colour.
    static func color(hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard let value = UInt32(cleaned, radix: 16) else { return muted }
        return Color(uiColor: uiColor(value))
    }

    private static func uiColor(_ hex: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

// MARK: - Preview data

extension WidgetSnapshot {
    /// Shown in the widget gallery before the app has written anything.
    static var preview: WidgetSnapshot {
        let day: TimeInterval = 86_400
        return WidgetSnapshot(generatedAt: .now, currencyCode: "PHP", items: [
            .init(id: UUID(), name: "Meralco", amount: 2_450, dueDate: .now.addingTimeInterval(day),
                  colorHex: "F26522", symbol: "bolt.fill"),
            .init(id: UUID(), name: "PLDT Fibr", amount: 1_699, dueDate: .now.addingTimeInterval(4 * day),
                  colorHex: "C8102E", symbol: "wifi"),
            .init(id: UUID(), name: "Maynilad", amount: nil, dueDate: .now.addingTimeInterval(9 * day),
                  colorHex: "0077C8", symbol: "drop.fill", isExpected: true),
        ])
    }
}
