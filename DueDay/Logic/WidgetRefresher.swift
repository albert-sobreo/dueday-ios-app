import Foundation
import SwiftData
import WidgetKit
import SwiftUI

/// Writes the bills the Home Screen and Lock Screen widgets show, then asks them to redraw.
/// Runs whenever reminders are rebuilt, which already happens after every change that matters:
/// opening or leaving the app, paying from a reminder, editing a bill, and a background refresh.
@MainActor
enum WidgetRefresher {
    /// Enough for the largest widget, with some spare for bills paid on the day.
    private static let maxItems = 12

    static func update(bills: [Bill], now: Date = .now, calendar: Calendar = .current) {
        var items: [WidgetSnapshot.Item] = []
        for bill in bills where !bill.isArchived {
            for instance in bill.instances ?? [] where !instance.isPaid {
                items.append(.init(
                    id: instance.id,
                    name: bill.name,
                    amount: instance.amount,
                    dueDate: instance.dueDate,
                    colorHex: bill.accentHex ?? bill.displayColor.hexString,
                    symbol: bill.displayIcon,
                    installmentLabel: instance.installmentLabel
                ))
            }
            // A variable account still waiting for this month's bill shows its usual due day.
            for due in bill.awaitedDueDates(now: now, calendar: calendar) {
                // A steady id per account and month, so an unchanged list doesn't redraw the widgets.
                var bytes = bill.id.uuid
                bytes.15 ^= UInt8(truncatingIfNeeded: calendar.component(.month, from: due))
                items.append(.init(
                    id: UUID(uuid: bytes),
                    name: bill.name,
                    amount: nil,
                    dueDate: due,
                    colorHex: bill.accentHex ?? bill.displayColor.hexString,
                    symbol: bill.displayIcon,
                    isExpected: true
                ))
            }
        }

        let snapshot = WidgetSnapshot(
            generatedAt: now,
            currencyCode: CurrencySetting.code,
            items: Array(items.sorted { $0.dueDate < $1.dueDate }.prefix(maxItems))
        )
        // Skip the redraw when nothing changed; widgets have a daily reload budget.
        let previous = WidgetSnapshot.load()
        guard previous.items != snapshot.items || previous.currencyCode != snapshot.currencyCode else { return }
        snapshot.save()
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.upcomingKind)
    }
}
