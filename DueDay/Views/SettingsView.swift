import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import UserNotifications
import CloudKit

struct SettingsView: View {
    @Query(sort: \Profile.sortOrder) private var profiles: [Profile]
    @AppStorage(selectedProfileKey) private var selectedProfileID = ""
    @AppStorage(AppearanceMode.storageKey) private var appearance = AppearanceMode.system.rawValue
    @AppStorage(CurrencySetting.storageKey) private var currencyCode = CurrencySetting.detectedCode
    @AppStorage(ReminderSettings.minutesKey) private var reminderMinutes = ReminderSettings.defaultMinutes
    @AppStorage(ReminderSettings.overdueKey) private var overdueReminders = ReminderSettings.overdueDefault
    @AppStorage(ReminderSettings.badgeKey) private var overdueBadge = ReminderSettings.badgeDefault
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var openURL
    @State private var showingProfiles = false
    @State private var confirmingClear = false
    @State private var notificationStatus: UNAuthorizationStatus = .notDetermined
    @State private var backupDocument: BackupDocument?
    @State private var exportingBackup = false
    @State private var importingBackup = false
    @State private var backupMessage: String?
    @AppStorage(AppLock.enabledKey) private var appLockEnabled = false
    @AppStorage(SyncSettings.enabledKey) private var iCloudSync = SyncSettings.enabledDefault
    @State private var iCloudAccount: CKAccountStatus?
    @State private var lockMessage: String?

    /// Turning the lock on or off asks for Face ID or the passcode first, so someone holding an
    /// unlocked phone can't switch it off.
    private var lockToggle: Binding<Bool> {
        Binding(
            get: { appLockEnabled },
            set: { wanted in
                guard wanted != appLockEnabled else { return }
                guard AppLock.isAvailable else {
                    lockMessage = "Set a passcode for this iPhone in the Settings app first. DueDay uses it to unlock."
                    return
                }
                Task {
                    let reason = wanted ? "Turn on the DueDay lock" : "Turn off the DueDay lock"
                    if await AppLock.authenticate(reason: reason) { appLockEnabled = wanted }
                }
            }
        )
    }

    /// One line under the sync switch: whether it's working, waiting for a relaunch, or needs iCloud.
    private var syncStatus: (text: String, symbol: String, ok: Bool)? {
        // Opening the database fills in the launch values read below.
        _ = AppContainer.shared
        if iCloudSync != AppContainer.syncRequestedAtLaunch {
            // The switch changed since launch; it applies after reopening the app.
            return iCloudSync
                ? (String(localized: "Starts syncing the next time you open DueDay"), "arrow.clockwise.icloud", true)
                : (String(localized: "Stops syncing the next time you open DueDay"), "icloud.slash", true)
        }
        guard iCloudSync else { return nil }
        if !AppContainer.isSyncing {
            return (String(localized: "Sync couldn't start. Your bills are still saved on this iPhone."), "exclamationmark.icloud", false)
        }
        switch iCloudAccount {
        case .available?:
            return (String(localized: "Syncing with iCloud"), "checkmark.icloud", true)
        case .noAccount?:
            return (String(localized: "Sign in to iCloud in the Settings app to sync"), "exclamationmark.icloud", false)
        case .restricted?, .temporarilyUnavailable?:
            return (String(localized: "iCloud isn't available right now"), "exclamationmark.icloud", false)
        default:
            return nil
        }
    }

    /// Saves everything to a file the user can keep in iCloud Drive or send to themselves.
    private func exportBackup() {
        do {
            backupDocument = BackupDocument(data: try BackupManager.makeBackup(from: modelContext))
            exportingBackup = true
        } catch {
            backupMessage = "The backup couldn't be made: \(error.localizedDescription)"
        }
    }

    private func importBackup(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            backupMessage = "The file couldn't be opened: \(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            // Read now, while access to the file is open. It ends when this function returns.
            guard let data = try? Data(contentsOf: url) else {
                backupMessage = "The file couldn't be read."
                return
            }
            let context = modelContext
            Task {
                do {
                    backupMessage = try await BackupManager.restore(data, into: context).message
                } catch {
                    backupMessage = error.localizedDescription
                }
            }
        }
    }

    #if DEBUG
    /// Adds the sample accounts and bills, then keeps generated bills and reminders up to date.
    private func loadSampleBills() {
        SampleData.populate(in: modelContext)
        ProfileSeeder.ensureDefault(in: modelContext)
        InstanceGenerator.generateAll(in: modelContext)
        let context = modelContext
        Task {
            try? context.save()
            await ReminderScheduler.reschedule(in: context)
        }
    }

    /// Wipes the store for testing, then brings back the default profile as on a fresh install.
    private func clearAllData() {
        try? modelContext.delete(model: Bill.self)
        try? modelContext.delete(model: BillInstance.self)
        try? modelContext.delete(model: Payment.self)
        try? modelContext.delete(model: CustomProvider.self)
        try? modelContext.delete(model: CustomPaymentMethod.self)
        try? modelContext.delete(model: Profile.self)
        try? modelContext.save()
        // Forget the choice, so the fresh Personal profile is selected like on a first launch.
        UserDefaults.standard.removeObject(forKey: selectedProfileKey)
        ProfileSeeder.ensureDefault(in: modelContext)
        let context = modelContext
        Task { await ReminderScheduler.reschedule(in: context) }
    }
    #endif

    /// The reminder time as a date, for the time picker.
    private var reminderTime: Binding<Date> {
        Binding(
            get: { ReminderSettings.date(on: .now) },
            set: { newValue in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: newValue)
                reminderMinutes = (parts.hour ?? 9) * 60 + (parts.minute ?? 0)
            }
        )
    }

    private var notificationsAllowed: Bool {
        notificationStatus == .authorized || notificationStatus == .provisional || notificationStatus == .ephemeral
    }

    /// The offered currencies, plus the region's own if it isn't in the list.
    private var currencyChoices: [String] {
        var codes = CurrencySetting.choices
        if !codes.contains(CurrencySetting.detectedCode) { codes.insert(CurrencySetting.detectedCode, at: 0) }
        return codes
    }

    private var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    var body: some View {
        Form {
            // The title is the first row, so it scrolls away with the page, like on Bills.
            Text("SETTINGS")
                .font(.barlow(60, weight: .medium, relativeTo: .largeTitle))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowBackground(Color.clear)
                // Same top and side spacing as the title on Bills (8 down, 20 in from the edge).
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 0, trailing: 0))

            Section {
                ForEach(profiles) { profile in
                    NavigationLink {
                        CutoffSetupView(profile: profile)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: profile.kind.symbol)
                                .font(.footnote)
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(Color(hex: profile.colorHex), in: .rect(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(profile.name).font(.outfit(16, weight: .semibold))
                                Text(CutoffSetupView.summary(for: profile.paydays))
                                    .font(.outfit(13))
                                    .foregroundStyle(Theme.mutedInk)
                            }
                        }
                    }
                }
            } header: {
                Text("Cutoffs")
            } footer: {
                Text("A cutoff is the stretch of the month between two paydays. DueDay adds up the bills in each one so you know how much to set aside before you're paid.")
            }

            Section {
                DatePicker("Remind me at", selection: reminderTime, displayedComponents: .hourAndMinute)
                Toggle("Remind me when a bill is overdue", isOn: $overdueReminders)
                    .tint(Theme.toggleOn)
                Toggle("Show overdue count on app icon", isOn: $overdueBadge)
                    .tint(Theme.toggleOn)

                if notificationsAllowed {
                    Label("Notifications are on", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Theme.paid)
                } else if notificationStatus == .notDetermined {
                    Button("Allow Notifications", systemImage: "bell.badge") {
                        Task {
                            _ = await ReminderScheduler.requestAuthorizationIfNeeded()
                            notificationStatus = await ReminderScheduler.authorizationStatus()
                            await ReminderScheduler.reschedule(in: modelContext)
                        }
                    }
                } else {
                    Label("Notifications are turned off for DueDay", systemImage: "bell.slash")
                        .foregroundStyle(Theme.warning)
                    Button("Open Settings", systemImage: "gearshape") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            } header: {
                Text("Reminders")
            } footer: {
                Text("Each bill reminds you on the days set in its own settings, at this time. An overdue bill reminds you every day for a week, then less often for up to a month, until it's paid. Reminders have Mark paid and snooze buttons.")
            }

            Section {
                Picker("Theme", selection: $appearance) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Appearance")
            } footer: {
                Text("System follows your iPhone's light or dark setting.")
            }

            Section {
                Picker("Currency", selection: $currencyCode) {
                    ForEach(currencyChoices, id: \.self) { code in
                        Text("\(CurrencySetting.symbol(for: code))  \(CurrencySetting.name(for: code))")
                            .tag(code)
                    }
                }
                .pickerStyle(.navigationLink)
            } header: {
                Text("Currency")
            } footer: {
                Text("Changes the symbol shown on amounts. Amounts you've entered stay the same and aren't converted.")
            }

            Section {
                Toggle("Lock DueDay", isOn: lockToggle)
                    .tint(Theme.toggleOn)
            } header: {
                Text("Privacy")
            } footer: {
                Text("Asks for Face ID, Touch ID or your passcode each time you open DueDay. Siri and reminder buttons still work while it's locked.")
            }

            Section {
                Toggle("Sync with iCloud", isOn: $iCloudSync)
                    .tint(Theme.toggleOn)
                if let status = syncStatus {
                    Label(status.text, systemImage: status.symbol)
                        .font(.outfit(14))
                        .foregroundStyle(status.ok ? Theme.paid : Theme.warning)
                }
            } header: {
                Text("iCloud")
            } footer: {
                Text("Keeps your bills, payments and receipts the same on every iPhone and iPad signed in to your Apple Account. They're stored in your private iCloud, which only you can see. Turning this on or off takes effect the next time you open DueDay.")
            }

            Section("Profiles") {
                Button("Manage Profiles", systemImage: "person.2") { showingProfiles = true }
            }

            Section {
                Button("Export Backup", systemImage: "square.and.arrow.up", action: exportBackup)
                Button("Import Backup", systemImage: "square.and.arrow.down") { importingBackup = true }
            } header: {
                Text("Backup")
            } footer: {
                Text("Save a backup file somewhere safe, such as iCloud Drive, so you can bring your bills back even without sync. Importing adds what's missing and never deletes or changes what you have.")
            }

            SupportSection()

            Section("About") {
                LabeledContent("Version", value: versionText)
                Label("DueDay has no accounts and no server. Your bills stay on your devices and, with sync on, your private iCloud.", systemImage: "lock.shield")
                    .font(.outfit(14))
                    .foregroundStyle(Theme.mutedInk)
            }

            #if DEBUG
            Section {
                Button("Load Sample Bills", systemImage: "tray.and.arrow.down") { loadSampleBills() }
                Button("Clear All Data", systemImage: "trash", role: .destructive) { confirmingClear = true }
            } header: {
                Text("Debug")
            } footer: {
                Text("Only in debug builds. Sample bills are added to what you have. Clear All Data removes every bill, payment, profile and custom provider, and cancels reminders.")
            }
            #endif
        }
        .dueDayForm()
        // A list starts with extra space at the top; remove it so the title sits where Bills' does.
        .contentMargins(.top, 0, for: .scrollContent)
        .ownsTopOfScreen()
        #if DEBUG
        .confirmationDialog("Clear all data?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Delete Everything", role: .destructive, action: clearAllData)
        } message: {
            Text("This can't be undone.")
        }
        #endif
        .fileExporter(
            isPresented: $exportingBackup,
            document: backupDocument,
            contentType: .json,
            defaultFilename: "DueDay Backup"
        ) { result in
            if case .failure(let error) = result {
                backupMessage = "The backup couldn't be saved: \(error.localizedDescription)"
            }
        }
        .fileImporter(isPresented: $importingBackup, allowedContentTypes: [.json], onCompletion: { result in
            importBackup(result.map { [$0] })
        })
        .alert(
            "Can't turn on the lock",
            isPresented: Binding(get: { lockMessage != nil }, set: { if !$0 { lockMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(lockMessage ?? "")
        }
        .alert(
            "Backup",
            isPresented: Binding(get: { backupMessage != nil }, set: { if !$0 { backupMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(backupMessage ?? "")
        }
        .task { notificationStatus = await ReminderScheduler.authorizationStatus() }
        .task(id: iCloudSync) {
            iCloudAccount = try? await CKContainer(identifier: AppContainer.cloudContainerID).accountStatus()
        }
        .onChange(of: reminderMinutes) {
            Task { await ReminderScheduler.reschedule(in: modelContext) }
        }
        .onChange(of: overdueReminders) {
            Task { await ReminderScheduler.reschedule(in: modelContext) }
        }
        .onChange(of: currencyCode) {
            // Redraws the widgets with the new symbol.
            Task { await ReminderScheduler.reschedule(in: modelContext) }
        }
        .onChange(of: overdueBadge) {
            Task { await ReminderScheduler.reschedule(in: modelContext) }
        }
        .sheet(isPresented: $showingProfiles) {
            ProfilesView(selectedID: $selectedProfileID)
        }
        .tipJarPresentations()
    }
}

/// Set a profile's paydays, which split each month into cutoffs.
struct CutoffSetupView: View {
    @Bindable var profile: Profile

    private static let maxPaydays = 4

    private static let quickSetups: [(title: String, days: [Int])] = [
        ("15th & 30th", [15, 30]),
        ("10th & 25th", [10, 25]),
        ("Once a month, 30th", [30]),
        ("No cutoffs", []),
    ]

    /// "Paydays: 15th, 30th" or "No cutoffs".
    static func summary(for paydays: [Int]) -> String {
        guard !paydays.isEmpty else { return "No cutoffs" }
        return "Paydays: " + paydays.sorted().map(ordinal).joined(separator: ", ")
    }

    static func ordinal(_ day: Int) -> String {
        let suffix: String
        if (11...13).contains(day % 100) {
            suffix = "th"
        } else {
            switch day % 10 {
            case 1: suffix = "st"
            case 2: suffix = "nd"
            case 3: suffix = "rd"
            default: suffix = "th"
            }
        }
        return "\(day)\(suffix)"
    }

    private var previewCutoffs: [Cutoff] {
        CutoffCalculator.cutoffs(paydays: profile.paydays, in: .now)
    }

    var body: some View {
        Form {
            Section {
                ForEach(profile.paydays.indices, id: \.self) { index in
                    Stepper(
                        "Payday \(index + 1): the \(Self.ordinal(profile.paydays[index]))",
                        value: $profile.paydays[index],
                        in: 1...31
                    )
                }
                .onDelete { profile.paydays.remove(atOffsets: $0) }

                if profile.paydays.count < Self.maxPaydays {
                    Button("Add Payday", systemImage: "plus") {
                        profile.paydays.append(profile.paydays.last.map { min($0 + 15, 30) } ?? 15)
                    }
                }
            } header: {
                Text("Paydays")
            } footer: {
                Text("Days of the month you get paid. Each cutoff runs from the day after one payday to the next, so with the 10th and 25th you get 26th–10th and 11th–25th. A payday later than a short month's last day moves to its last day.")
            }

            Section("Quick setup") {
                ForEach(Self.quickSetups, id: \.title) { setup in
                    Button {
                        profile.paydays = setup.days
                    } label: {
                        HStack {
                            Text(setup.title).foregroundStyle(Theme.ink)
                            Spacer()
                            if profile.paydays.sorted() == setup.days.sorted() {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                            }
                        }
                    }
                }
            }

            Section {
                if previewCutoffs.isEmpty {
                    Text("No cutoffs. Add a payday to split the month.")
                        .foregroundStyle(Theme.mutedInk)
                } else {
                    ForEach(previewCutoffs.indices, id: \.self) { index in
                        let cutoff = previewCutoffs[index]
                        HStack {
                            Text(cutoff.longTitle())
                                .font(.outfit(16, weight: .semibold))
                            Spacer()
                            if let payday = cutoff.payday {
                                Text("Payday \(payday.formatted(.dateTime.month(.abbreviated).day()))")
                                    .font(.outfit(14))
                                    .foregroundStyle(Theme.paid)
                            }
                        }
                    }
                }
            } header: {
                Text("This month")
            }
        }
        .dueDayForm()
        .navigationTitle("\(profile.name) cutoffs")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            // Keep paydays sorted and free of duplicates.
            profile.paydays = Array(Set(profile.paydays)).sorted()
        }
    }
}
