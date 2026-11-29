import Foundation
import SwiftData

/// The app's one database. The app and its Shortcuts/Siri actions share it, so they always see the
/// same bills. With iCloud sync on, SwiftData mirrors it to the person's private iCloud database,
/// so every device signed in to the same Apple Account sees the same bills.
enum AppContainer {
    /// Must match `com.apple.developer.icloud-container-identifiers` in Config/DueDay.entitlements.
    nonisolated static let cloudContainerID = "iCloud.com.albert.dueday"

    nonisolated static let shared: ModelContainer = makeContainer()

    /// Whether this launch is syncing with iCloud. False when sync is off in Settings, or when the
    /// iCloud store couldn't be opened and the app fell back to a local-only one.
    nonisolated(unsafe) private(set) static var isSyncing = false
    /// The sync setting as it was when this launch opened the database.
    nonisolated(unsafe) private(set) static var syncRequestedAtLaunch = false

    nonisolated private static func makeContainer() -> ModelContainer {
        let schema = Schema([
            Profile.self, CustomProvider.self, CustomPaymentMethod.self,
            Bill.self, BillInstance.self, Payment.self
        ])

        syncRequestedAtLaunch = SyncSettings.enabled
        if syncRequestedAtLaunch {
            do {
                let config = ModelConfiguration(schema: schema, cloudKitDatabase: .private(cloudContainerID))
                let container = try ModelContainer(for: schema, configurations: [config])
                isSyncing = true
                return container
            } catch {
                // Never lose access to the bills over a sync problem: open the same store without iCloud.
                print("DueDay: iCloud store unavailable, using local only: \(error)")
            }
        }

        do {
            let config = ModelConfiguration(schema: schema, cloudKitDatabase: .none)
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            fatalError("Could not create the model container: \(error)")
        }
    }
}

/// The "Sync with iCloud" setting. It's read once when the app starts, so a change applies the next
/// time DueDay is opened.
enum SyncSettings {
    nonisolated static let enabledKey = "iCloudSync"
    nonisolated static let enabledDefault = true

    nonisolated static var enabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? enabledDefault
    }
}
