import Foundation
import SwiftData

/// Tidies up the copies that iCloud sync can leave behind. Each device fills in upcoming bills and a
/// starting "Personal" profile on its own, so after two devices sync the same month's bill or
/// profile can exist twice. This merges them, keeping whatever has a payment or details on it.
/// Safe to run any time; it does nothing when there are no copies.
@MainActor
enum SyncCleanup {
    static func run(in context: ModelContext) {
        var changed = false
        changed = mergeInstances(in: context) || changed
        changed = mergeProfiles(in: context) || changed
        changed = mergePaymentMethods(in: context) || changed
        if changed { try? context.save() }
    }

    /// Fixed bills are generated one per period, so two with the same period are copies. Bills on a
    /// variable account are added by hand and left alone.
    private static func mergeInstances(in context: ModelContext) -> Bool {
        let bills = (try? context.fetch(FetchDescriptor<Bill>())) ?? []
        var changed = false
        for bill in bills where bill.amountType == .fixed {
            let groups = Dictionary(grouping: bill.instances ?? [], by: \.periodKey)
            for (_, copies) in groups where copies.count > 1 {
                let ranked = copies.sorted(by: isBetterKeeper)
                guard let keeper = ranked.first else { continue }
                for extra in ranked.dropFirst() {
                    // Don't lose a payment or a scan that only the copy has.
                    // The keeper is ranked first, so it only lacks payments when no copy has any.
                    if (keeper.payments ?? []).isEmpty {
                        for payment in Array(extra.payments ?? []) {
                            payment.instance = keeper
                            keeper.isPaid = true
                        }
                    }
                    // If both copies were paid, keep the copy's receipt when the keeper has none.
                    if let receipt = extra.latestPayment?.receiptData,
                       let kept = keeper.latestPayment, kept.receiptData == nil {
                        kept.receiptData = receipt
                    }
                    if keeper.attachment == nil, let scan = extra.attachment { keeper.attachment = scan }
                    if keeper.billingPeriod == nil { keeper.billingPeriod = extra.billingPeriod }
                    context.delete(extra)
                    changed = true
                }
            }
        }
        return changed
    }

    /// Paid beats unpaid, then one with payments recorded, then one with an amount, then the oldest.
    private static func isBetterKeeper(_ a: BillInstance, _ b: BillInstance) -> Bool {
        if a.isPaid != b.isPaid { return a.isPaid }
        let aPayments = !(a.payments ?? []).isEmpty, bPayments = !(b.payments ?? []).isEmpty
        if aPayments != bPayments { return aPayments }
        if (a.amount != nil) != (b.amount != nil) { return a.amount != nil }
        if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
        return a.id.uuidString < b.id.uuidString
    }

    /// A profile with the same name and kind as another, and no bills of its own, is the starting
    /// profile a second device made before the first device's bills arrived.
    private static func mergeProfiles(in context: ModelContext) -> Bool {
        let profiles = (try? context.fetch(FetchDescriptor<Profile>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        let groups = Dictionary(grouping: profiles) { "\($0.name.lowercased())|\($0.kind.rawValue)" }
        var changed = false
        for (_, copies) in groups where copies.count > 1 {
            let keeper = copies.first { !($0.bills ?? []).isEmpty } ?? copies[0]
            for extra in copies where extra !== keeper && (extra.bills ?? []).isEmpty {
                if UserDefaults.standard.string(forKey: selectedProfileKey) == extra.id.uuidString {
                    UserDefaults.standard.set(keeper.id.uuidString, forKey: selectedProfileKey)
                }
                context.delete(extra)
                changed = true
            }
        }
        return changed
    }

    /// Payments refer to custom methods by name, so extra copies of a name can simply go.
    private static func mergePaymentMethods(in context: ModelContext) -> Bool {
        let methods = (try? context.fetch(FetchDescriptor<CustomPaymentMethod>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        var seen = Set<String>()
        var changed = false
        for method in methods {
            if seen.insert(method.name.lowercased()).inserted { continue }
            context.delete(method)
            changed = true
        }
        return changed
    }
}
