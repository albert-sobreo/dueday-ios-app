import Foundation
import SwiftData
import UserNotifications

/// When reminders go off, shared by the scheduler and the screens that show it.
enum ReminderSettings {
    static let minutesKey = "reminderMinutes"
    /// 9:00 AM, as minutes after midnight.
    static let defaultMinutes = 9 * 60

    static var minutes: Int {
        UserDefaults.standard.object(forKey: minutesKey) as? Int ?? defaultMinutes
    }

    /// Whether an unpaid bill keeps reminding after its due date. On unless the person turns it off.
    static let overdueKey = "overdueReminders"
    static let overdueDefault = true
    /// Days after the due date that an overdue reminder goes off: every day for the first week,
    /// then less often, up to a month late.
    static let overdueOffsets = [1, 2, 3, 4, 5, 6, 7, 10, 14, 21, 30]

    /// Whether the app icon shows how many bills are overdue. On unless the person turns it off.
    static let badgeKey = "overdueBadge"
    static let badgeDefault = true

    static var badgeEnabled: Bool {
        UserDefaults.standard.object(forKey: badgeKey) as? Bool ?? badgeDefault
    }

    static var overdueEnabled: Bool {
        UserDefaults.standard.object(forKey: overdueKey) as? Bool ?? overdueDefault
    }

    /// The time of day on a given date.
    static func date(on day: Date, calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: day)
        return calendar.date(byAdding: .minute, value: minutes, to: start) ?? start
    }
}

/// Schedules local notifications for unpaid bills and for variable accounts that are waiting for a bill:
/// nudges to add it, and reminders before its usual due day even while the amount is unknown.
/// iOS keeps only 64 pending notifications per app, so the soonest ones are scheduled and the rest
/// are topped up each time the app opens or goes to the background.
@MainActor
enum ReminderScheduler {
    static let billCategory = "BILL_REMINDER"
    static let markPaidAction = "MARK_PAID"
    static let snoozeHourAction = "SNOOZE_HOUR"
    static let snoozeTomorrowAction = "SNOOZE_TOMORROW"
    private static let limit = 60

    private static var center: UNUserNotificationCenter { .current() }

    /// Registers the buttons shown on bill reminders: Mark paid, and two ways to be reminded again.
    static func registerCategories() {
        let markPaid = UNNotificationAction(
            identifier: markPaidAction, title: String(localized: "Mark paid"), options: [],
            icon: UNNotificationActionIcon(systemImageName: "checkmark.circle")
        )
        let snoozeHour = UNNotificationAction(
            identifier: snoozeHourAction, title: String(localized: "Remind me in 1 hour"), options: [],
            icon: UNNotificationActionIcon(systemImageName: "clock")
        )
        let snoozeTomorrow = UNNotificationAction(
            identifier: snoozeTomorrowAction, title: String(localized: "Remind me tomorrow"), options: [],
            icon: UNNotificationActionIcon(systemImageName: "sunrise")
        )
        let category = UNNotificationCategory(
            identifier: billCategory, actions: [markPaid, snoozeHour, snoozeTomorrow], intentIdentifiers: []
        )
        center.setNotificationCategories([category])
    }

    static func authorizationStatus() async -> UNAuthorizationStatus {
        await center.notificationSettings().authorizationStatus
    }

    /// Asks for permission the first time. Does nothing if the person has already answered.
    @discardableResult
    static func requestAuthorizationIfNeeded() async -> Bool {
        let status = await authorizationStatus()
        switch status {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        default:
            return false
        }
    }

    /// Replaces all pending reminders with ones built from the current bills.
    static func reschedule(in context: ModelContext) async {
        // The widgets show the same unpaid bills, so keep them in step, notifications or not.
        WidgetRefresher.update(bills: (try? context.fetch(FetchDescriptor<Bill>())) ?? [])

        let status = await authorizationStatus()
        guard status == .authorized || status == .provisional || status == .ephemeral else {
            center.removeAllPendingNotificationRequests()
            return
        }

        let calendar = Calendar.current
        let now = Date.now
        var pending: [(date: Date, request: UNNotificationRequest)] = []

        let profileCount = (try? context.fetchCount(FetchDescriptor<Profile>())) ?? 0
        let bills = (try? context.fetch(FetchDescriptor<Bill>())) ?? []

        // Due dates of every unpaid bill, so each overdue reminder can set the app icon's count
        // to how many will be overdue when it goes off.
        let unpaidDueDays = bills.filter { !$0.isArchived }
            .flatMap { $0.instances ?? [] }
            .filter { !$0.isPaid }
            .map { calendar.startOfDay(for: $0.dueDate) }
        let showBadge = ReminderSettings.badgeEnabled
        func overdueCount(on date: Date) -> Int {
            let day = calendar.startOfDay(for: date)
            return unpaidDueDays.filter { $0 < day }.count
        }
        try? await center.setBadgeCount(showBadge ? overdueCount(on: now) : 0)

        let snoozes = Snoozes.active(now: now)

        for bill in bills where !bill.isArchived {
            let prefix = profileCount > 1 ? (bill.profile.map { "\($0.name) · " } ?? "") : ""

            // Reminders before each unpaid bill is due.
            for instance in bill.instances ?? [] where !instance.isPaid {
                for offset in Set(bill.reminderOffsets) {
                    guard let day = calendar.date(byAdding: .day, value: -offset, to: instance.dueDate) else { continue }
                    let fireDate = ReminderSettings.date(on: day, calendar: calendar)
                    guard fireDate > now else { continue }

                    let content = UNMutableNotificationContent()
                    content.title = prefix + bill.name
                    content.body = body(for: instance, daysBefore: offset)
                    content.sound = .default
                    content.categoryIdentifier = billCategory
                    content.userInfo = ["instanceID": instance.id.uuidString]
                    pending.append((fireDate, request(
                        id: "bill-\(instance.id.uuidString)-\(offset)", content: content, date: fireDate, calendar: calendar
                    )))
                }
            }

            // Follow-ups after the due date, until the bill is paid. Ones already in the past are skipped.
            if ReminderSettings.overdueEnabled {
                for instance in bill.instances ?? [] where !instance.isPaid {
                    for offset in ReminderSettings.overdueOffsets {
                        guard let day = calendar.date(byAdding: .day, value: offset, to: instance.dueDate) else { continue }
                        let fireDate = ReminderSettings.date(on: day, calendar: calendar)
                        guard fireDate > now else { continue }

                        let content = UNMutableNotificationContent()
                        content.title = prefix + bill.name
                        content.body = overdueBody(for: instance, daysLate: offset)
                        content.sound = .default
                        content.categoryIdentifier = billCategory
                        content.userInfo = ["instanceID": instance.id.uuidString]
                        if showBadge { content.badge = NSNumber(value: overdueCount(on: fireDate)) }
                        pending.append((fireDate, request(
                            id: "overdue-\(instance.id.uuidString)-\(offset)", content: content, date: fireDate, calendar: calendar
                        )))
                    }
                }
            }

            // Reminders the person asked for again with a snooze button.
            for instance in bill.instances ?? [] where !instance.isPaid {
                guard let fireDate = snoozes[instance.id] else { continue }
                let content = UNMutableNotificationContent()
                content.title = prefix + bill.name
                let late = instance.daysOverdue(now: fireDate, calendar: calendar)
                content.body = late > 0
                    ? overdueBody(for: instance, daysLate: late)
                    : body(for: instance, daysBefore: max(calendar.dateComponents(
                        [.day], from: calendar.startOfDay(for: fireDate), to: calendar.startOfDay(for: instance.dueDate)
                    ).day ?? 0, 0))
                content.sound = .default
                content.categoryIdentifier = billCategory
                content.userInfo = ["instanceID": instance.id.uuidString]
                pending.append((fireDate, request(
                    id: "snooze-\(instance.id.uuidString)", content: content, date: fireDate, calendar: calendar
                )))
            }

            // Reminders before a variable account's usual due day while that month's bill is still
            // missing. There's no bill to pay yet, so they carry no "Mark paid" button.
            for due in bill.awaitedDueDates(now: now, calendar: calendar) {
                let key = calendar.component(.year, from: due) * 100 + calendar.component(.month, from: due)
                for offset in Set(bill.reminderOffsets) {
                    guard let day = calendar.date(byAdding: .day, value: -offset, to: due) else { continue }
                    let fireDate = ReminderSettings.date(on: day, calendar: calendar)
                    guard fireDate > now else { continue }

                    let content = UNMutableNotificationContent()
                    content.title = prefix + bill.name
                    content.body = awaitedBody(daysBefore: offset)
                    content.sound = .default
                    pending.append((fireDate, request(
                        id: "awaited-\(bill.id.uuidString)-\(key)-\(offset)", content: content, date: fireDate, calendar: calendar
                    )))
                }
            }

            // Nudges for a variable account whose bill hasn't been added yet, repeated until it is.
            for (index, nudge) in nudgeDates(for: bill, now: now, calendar: calendar).enumerated() {
                let content = UNMutableNotificationContent()
                content.title = prefix + bill.name
                content.body = "Has this month's bill arrived? Add the amount and due date."
                content.sound = .default
                pending.append((nudge, request(
                    id: "nudge-\(bill.id.uuidString)-\(index)", content: content, date: nudge, calendar: calendar
                )))
            }
        }

        center.removeAllPendingNotificationRequests()
        let scheduled = pending.sorted(by: { $0.date < $1.date }).prefix(limit)
        for item in scheduled {
            try? await center.add(item.request)
        }

        // After the last reminder nothing else is lined up until the app runs again, so ask the person
        // to open it. Opening the app (or a background refresh) moves this further out each time.
        if let last = scheduled.last?.date, let fireDate = keepGoingDate(after: last, calendar: calendar) {
            let content = UNMutableNotificationContent()
            content.title = "DueDay"
            content.body = "Open DueDay so your bill reminders keep coming."
            content.sound = .default
            try? await center.add(request(id: "keep-going", content: content, date: fireDate, calendar: calendar))
        }
    }

    // MARK: Helpers

    private static func request(id: String, content: UNNotificationContent, date: Date, calendar: Calendar) -> UNNotificationRequest {
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        return UNNotificationRequest(identifier: id, content: content, trigger: trigger)
    }

    private static func body(for instance: BillInstance, daysBefore: Int) -> String {
        let when: String
        switch daysBefore {
        case 0: when = "Due today"
        case 1: when = "Due tomorrow"
        default: when = "Due in \(daysBefore) days"
        }
        var parts = [when]
        if let amount = instance.amount { parts.append(amount.currencyString) }
        // "Due in 3 days · ₱2,000.00 · Final payment" or "… · Payment 7 of 24".
        if instance.isFinalInstallment {
            parts.append(String(localized: "Final payment"))
        } else if let label = instance.installmentLabel {
            parts.append(String(localized: "Payment \(label)"))
        }
        return parts.joined(separator: " · ")
    }

    static func overdueBody(for instance: BillInstance, daysLate: Int) -> String {
        let late = daysLate == 1 ? "Overdue by 1 day" : "Overdue by \(daysLate) days"
        var parts = [late]
        if let amount = instance.amount { parts.append(amount.currencyString) }
        // After the first few days, say plainly that it still needs paying.
        if daysLate >= 3 { parts.append(String(localized: "Still unpaid")) }
        return parts.joined(separator: " · ")
    }

    /// The day after the last scheduled reminder, at the usual reminder time.
    static func keepGoingDate(after last: Date, calendar: Calendar = .current) -> Date? {
        guard let nextDay = calendar.date(byAdding: .day, value: 1, to: last) else { return nil }
        return ReminderSettings.date(on: nextDay, calendar: calendar)
    }

    /// For a due-date reminder on a variable account whose bill hasn't been added yet.
    static func awaitedBody(daysBefore: Int) -> String {
        let when: String
        switch daysBefore {
        case 0: when = "Usually due today"
        case 1: when = "Usually due tomorrow"
        default: when = "Usually due in \(daysBefore) days"
        }
        return "\(when) · Amount not added yet"
    }

    /// Days after the usual arrival day that the nudge repeats, until the bill is added.
    static let nudgeRepeats = [0, 3, 6]

    /// The upcoming nudges: on the account's usual arrival day and a few days after, this month and
    /// next. A month is skipped once a bill was added in it, or on or after its arrival day.
    static func nudgeDates(for bill: Bill, now: Date, calendar: Calendar = .current) -> [Date] {
        guard bill.amountType == .variable, !bill.isArchived, let day = bill.expectedDay else { return [] }
        let createdDates = (bill.instances ?? []).map(\.createdAt)

        var dates: [Date] = []
        for monthOffset in 0...1 {
            guard let month = calendar.date(byAdding: .month, value: monthOffset, to: now),
                  let monthStart = calendar.dateInterval(of: .month, for: month)?.start,
                  let length = calendar.range(of: .day, in: .month, for: monthStart)?.count,
                  let arrival = calendar.date(byAdding: .day, value: min(day, length) - 1, to: monthStart)
            else { continue }
            let added = createdDates.contains {
                calendar.isDate($0, equalTo: monthStart, toGranularity: .month) || $0 >= arrival
            }
            guard !added else { continue }
            for repeatDays in nudgeRepeats {
                guard let target = calendar.date(byAdding: .day, value: repeatDays, to: arrival) else { continue }
                let fireDate = ReminderSettings.date(on: target, calendar: calendar)
                if fireDate > now { dates.append(fireDate) }
            }
        }
        return dates
    }
}

/// Handles taps on notifications, including the "Mark paid" button.
@MainActor
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    var container: ModelContainer?

    /// Show reminders as banners even while the app is open.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let idString = response.notification.request.content.userInfo["instanceID"] as? String,
              let id = UUID(uuidString: idString)
        else { return }
        switch response.actionIdentifier {
        case ReminderScheduler.markPaidAction:
            await markPaid(instanceID: id)
        case ReminderScheduler.snoozeHourAction:
            await snooze(instanceID: id, until: Date.now.addingTimeInterval(60 * 60))
        case ReminderScheduler.snoozeTomorrowAction:
            let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: .now) ?? .now
            await snooze(instanceID: id, until: ReminderSettings.date(on: tomorrow))
        default:
            break
        }
    }

    /// Remembers when to remind again, then rebuilds the reminders so it's included.
    private func snooze(instanceID: UUID, until date: Date) async {
        Snoozes.set(instanceID, until: date)
        guard let context = container?.mainContext else { return }
        await ReminderScheduler.reschedule(in: context)
    }

    /// Pays the bill with its known amount and usual method, then refreshes the reminders.
    private func markPaid(instanceID: UUID) async {
        guard let context = container?.mainContext else { return }
        let descriptor = FetchDescriptor<BillInstance>(predicate: #Predicate { $0.id == instanceID })
        guard let instance = (try? context.fetch(descriptor))?.first, !instance.isPaid else { return }
        if instance.quickPay(in: context) {
            try? context.save()
            await ReminderScheduler.reschedule(in: context)
        }
    }
}

/// Reminders snoozed from a notification, by bill instance. They're kept in UserDefaults because
/// every reschedule replaces all pending notifications and rebuilds them from here.
enum Snoozes {
    private static let key = "snoozedReminders"

    static func set(_ instanceID: UUID, until date: Date) {
        var all = stored()
        all[instanceID.uuidString] = date.timeIntervalSince1970
        UserDefaults.standard.set(all, forKey: key)
    }

    /// Snoozes still in the future. Ones that already went off are dropped.
    static func active(now: Date = .now) -> [UUID: Date] {
        var result: [UUID: Date] = [:]
        var kept: [String: Double] = [:]
        for (id, time) in stored() {
            let date = Date(timeIntervalSince1970: time)
            guard date > now, let uuid = UUID(uuidString: id) else { continue }
            result[uuid] = date
            kept[id] = time
        }
        UserDefaults.standard.set(kept, forKey: key)
        return result
    }

    private static func stored() -> [String: Double] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
    }
}
