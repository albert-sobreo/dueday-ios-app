import Foundation

/// What the widgets show, written by the app into the shared App Group folder and read by the
/// widget extension. The widgets never open the bill database themselves, so they stay fast and
/// can't interfere with iCloud sync. This file is part of both the app and the widget targets.
nonisolated struct WidgetSnapshot: Codable, Sendable {
    nonisolated struct Item: Codable, Sendable, Identifiable, Hashable {
        var id: UUID
        var name: String
        /// Nil while a variable account's bill hasn't been added yet.
        var amount: Decimal?
        var dueDate: Date
        var colorHex: String?
        var symbol: String
        /// "7 of 24" for an installment payment.
        var installmentLabel: String?
        /// True for a variable account's usual due day, before the bill itself is added.
        var isExpected: Bool = false
    }

    var generatedAt: Date
    var currencyCode: String
    /// Unpaid bills, soonest first, overdue ones included.
    var items: [Item]

    static let empty = WidgetSnapshot(generatedAt: .distantPast, currencyCode: "PHP", items: [])

    // MARK: Shared storage

    /// Must match `com.apple.security.application-groups` in both targets' entitlements.
    static let appGroupID = "group.com.albert.dueday"
    /// The kind string of the widgets, used to reload them.
    static let upcomingKind = "UpcomingBills"

    private static var fileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent("widget-snapshot.json")
    }

    static func load() -> WidgetSnapshot {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
        else { return .empty }
        return snapshot
    }

    func save() {
        guard let url = Self.fileURL, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Helpers for display

    /// Whole days from `date` to the due date: negative when overdue, 0 on the day.
    static func daysUntil(_ dueDate: Date, from date: Date, calendar: Calendar = .current) -> Int {
        calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: dueDate)
        ).day ?? 0
    }

    /// "Overdue 2 days", "Due today", "Due tomorrow", "Due in 5 days", or "Usually due …".
    static func dueText(for item: Item, from date: Date, calendar: Calendar = .current) -> String {
        let days = daysUntil(item.dueDate, from: date, calendar: calendar)
        let text: String
        switch days {
        case ..<(-1): text = String(localized: "Overdue \(-days) days")
        case -1: text = String(localized: "Overdue 1 day")
        case 0: text = String(localized: "Due today")
        case 1: text = String(localized: "Due tomorrow")
        default: text = String(localized: "Due in \(days) days")
        }
        return item.isExpected ? String(localized: "Usually \(text.lowercased())") : text
    }

    func amountText(for item: Item) -> String {
        guard let amount = item.amount else { return String(localized: "Amount not added") }
        return amount.formatted(.currency(code: currencyCode))
    }

    /// Total of the bills due on or before `day` (overdue included) that have an amount.
    func total(dueBy day: Date, calendar: Calendar = .current) -> Decimal {
        let end = calendar.startOfDay(for: day)
        return items
            .filter { calendar.startOfDay(for: $0.dueDate) <= end }
            .compactMap(\.amount)
            .reduce(0, +)
    }
}
