import UIKit
import UserNotifications
import CoreData

final class NotificationManager: NSObject {
    static let shared = NotificationManager()

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    // MARK: - Permission

    func requestPermission(completion: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .badge, .sound]
        ) { granted, _ in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    /// Asks iOS for permission if it has never been asked and the in-app Reminders
    /// toggle is on. Before 1.2.1 the only prompt lived in onboarding, so anyone who
    /// tapped "Not now" there had Reminders showing ON in Settings while iOS had never
    /// been asked — nothing was delivered and StreakMed didn't appear in iOS Settings.
    /// `completion(true)` only when permission was just granted (caller reschedules).
    func requestIfNeeded(completion: @escaping (Bool) -> Void) {
        guard Self.remindersEnabled else { completion(false); return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            self.requestPermission(completion: completion)
        }
    }

    /// The in-app "Reminders" toggle. Default (true) is registered in StreakMedApp.init.
    static var remindersEnabled: Bool {
        UserDefaults.standard.bool(forKey: "notificationsEnabled")
    }

    var permissionStatus: UNAuthorizationStatus = .notDetermined

    /// Clears the red app-icon badge (every reminder sets it to 1).
    func clearBadge() {
        UNUserNotificationCenter.current().setBadgeCount(0)
    }

    func checkPermissionStatus(completion: @escaping (UNAuthorizationStatus) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                self.permissionStatus = settings.authorizationStatus
                completion(settings.authorizationStatus)
            }
        }
    }

    // MARK: - Dose keys

    /// Stable key for one dose slot: "<med UUID>|<dose index>". Carried in each
    /// notification's userInfo["doses"] so actions know exactly what to log.
    static func doseKey(_ med: Medication, _ index: Int) -> String? {
        med.id.map { "\($0.uuidString)|\(index)" }
    }

    /// Notifications scheduled by 1.2.1 or earlier have no userInfo; map their
    /// IDs ("<notificationID>_dose_1[_followup][_wdN][_snooze]") to a dose key.
    func legacyDoseKey(notificationID id: String, in meds: [Medication]) -> String? {
        var base = id
        while base.hasSuffix("_snooze") { base = String(base.dropLast("_snooze".count)) }
        if let r = base.range(of: #"_wd[1-7]$"#, options: .regularExpression) { base.removeSubrange(r) }
        if base.hasSuffix("_followup") { base = String(base.dropLast("_followup".count)) }
        for med in meds {
            guard let medBase = med.notificationID else { continue }
            for i in 0..<med.doseSlots where base == "\(medBase)_dose_\(i)" {
                return Self.doseKey(med, i)
            }
        }
        return nil
    }

    // MARK: - Schedule (grouped by time)
    //
    // Doses due at the same time share ONE notification ("Time for your meds:
    // A, B, C" + Mark All Taken) instead of one per med — three meds at 8 AM
    // used to buzz three times. There are two streams per time: the reminder
    // (dose time − lead) and the missed-dose follow-up (dose time + N hours).
    //
    // Everything is rebuilt from scratch on every change (dose taken/undone,
    // med added/edited/deleted, skip day, settings, each app open):
    //   • same meds every day at a time → one daily trigger   "grp_r_0800"
    //   • otherwise one weekly trigger per weekday            "grp_r_0800_wd3"
    //   • a dose day whose occurrence is still ahead but has doses already
    //     logged (or the day skipped): that weekday becomes a one-shot today
    //     listing only what's left ("…_wd3_now") + a one-shot for next week;
    //     the other six days keep repeating, so reminders continue even if
    //     the app isn't opened for days (the old "took it early" gap).

    private struct Slot {
        let med: Medication
        let index: Int
        let key: String
        let minute: Int          // dose time, minutes after midnight
        let days: Set<Int>       // Calendar weekdays (1 = Sunday)
        let totalDoses: Int
    }

    private var followUpMinutes: Int? {
        guard UserDefaults.standard.bool(forKey: "missedDoseReminderEnabled") else { return nil }
        let h = UserDefaults.standard.integer(forKey: "missedDoseFollowUpHours")
        return max(1, h == 0 ? 2 : h) * 60
    }

    /// Serial: rebuilds never interleave (a stale pending list could otherwise
    /// leave an old request behind).
    private let scheduleQueue = DispatchQueue(label: "streakmed.notifications")

    /// Rebuilds every dose reminder. Call on the main thread (reads CoreData).
    /// - takenKeys: dose keys logged on a given day. isSkipped: user skip days.
    func rebuild(meds: [Medication],
                 takenKeys: (Date) -> Set<String>,
                 isSkipped: (Date) -> Bool,
                 completion: (() -> Void)? = nil) {
        let cal   = Calendar.current
        let now   = Date()
        let today = cal.startOfDay(for: now)
        let yesterday = cal.date(byAdding: .day, value: -1, to: today)!

        // What's already handled per dose day (nil = whole day skipped)
        var done: [Date: Set<String>?] = [:]
        // updateValue, not subscript: `done[d] = nil` would delete the entry
        for d in [yesterday, today] { done.updateValue(isSkipped(d) ? nil : takenKeys(d), forKey: d) }
        let takenRecently = takenKeys(today).union(takenKeys(yesterday))

        var requests: [UNNotificationRequest] = []
        var activeKeys = Set<String>()

        if Self.remindersEnabled {
            let slots: [Slot] = meds.flatMap { med -> [Slot] in
                let times = med.doseTimesArray
                return times.enumerated().compactMap { i, t in
                    guard let key = Self.doseKey(med, i) else { return nil }
                    let c = cal.dateComponents([.hour, .minute], from: t)
                    return Slot(med: med, index: i, key: key,
                                minute: (c.hour ?? 0) * 60 + (c.minute ?? 0),
                                days: med.scheduledWeekdays, totalDoses: times.count)
                }
            }
            activeKeys = Set(slots.map(\.key))

            let lead = UserDefaults.standard.integer(forKey: "reminderLeadMinutes")
            var streams: [(kind: String, offset: Int)] = [("r", -lead)]
            if let f = followUpMinutes { streams.append(("f", f)) }

            for (kind, offset) in streams {
                for (minute, group) in Dictionary(grouping: slots, by: \.minute) {
                    let base = String(format: "grp_%@_%02d%02d", kind, minute / 60, minute % 60)
                    func fire(_ doseDay: Date) -> Date {
                        let dose = cal.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: doseDay) ?? doseDay
                        return cal.date(byAdding: .minute, value: offset, to: dose) ?? dose
                    }
                    func due(_ w: Int) -> [Slot] {
                        group.filter { $0.days.contains(w) }
                             .sorted { ($0.med.sortOrder, $0.index) < ($1.med.sortOrder, $1.index) }
                    }
                    func content(_ items: [Slot]) -> UNMutableNotificationContent {
                        makeContent(items, kind: kind, lead: lead)
                    }

                    // Dose days still ahead with something already logged/skipped
                    var overrides: [Int: (doseDay: Date, remaining: [Slot])] = [:]
                    for d in [yesterday, today] where fire(d) > now {
                        let w = cal.component(.weekday, from: d)
                        let items = due(w)
                        guard !items.isEmpty, let entry = done[d] else { continue }
                        let remaining = entry.map { logged in items.filter { !logged.contains($0.key) } } ?? []
                        if remaining.count < items.count { overrides[w] = (d, remaining) }
                    }

                    let perDay = (1...7).map { due($0).map(\.key) }
                    if overrides.isEmpty, !perDay[0].isEmpty, Set(perDay).count == 1 {
                        // Same meds every day → one daily trigger
                        let c = cal.dateComponents([.hour, .minute], from: fire(today))
                        requests.append(.init(identifier: base, content: content(due(1)),
                                              trigger: UNCalendarNotificationTrigger(dateMatching: c, repeats: true)))
                        continue
                    }
                    let todayW = cal.component(.weekday, from: today)
                    for w in 1...7 {
                        let items = due(w)
                        guard !items.isEmpty else { continue }
                        let wid = "\(base)_wd\(w)"
                        if let o = overrides[w] {
                            if !o.remaining.isEmpty {
                                requests.append(oneShot("\(wid)_now", at: fire(o.doseDay), content(o.remaining)))
                            }
                            let nextWeek = cal.date(byAdding: .day, value: 7, to: o.doseDay)!
                            requests.append(oneShot(wid, at: fire(nextWeek), content(items)))
                        } else {
                            let doseDay = cal.date(byAdding: .day, value: (w - todayW + 7) % 7, to: today)!
                            let c = cal.dateComponents([.weekday, .hour, .minute], from: fire(doseDay))
                            requests.append(.init(identifier: wid, content: content(items),
                                                  trigger: UNCalendarNotificationTrigger(dateMatching: c, repeats: true)))
                        }
                    }
                }
            }
        }

        // A notification is "done" once every dose it lists is logged or its
        // meds are gone. Pending snoozes that aren't done survive the rebuild.
        func isDone(_ userInfo: [AnyHashable: Any]) -> Bool {
            guard let keys = userInfo["doses"] as? [String], !keys.isEmpty else { return false }
            return keys.allSatisfy { takenRecently.contains($0) || !activeKeys.contains($0) }
        }
        let enabled = Self.remindersEnabled

        scheduleQueue.async {
            let center = UNUserNotificationCenter.current()
            let wait = DispatchSemaphore(value: 0)

            var pending: [UNNotificationRequest] = []
            center.getPendingNotificationRequests { pending = $0; wait.signal() }
            wait.wait()
            let stale = pending.filter { req in
                // Keep refill alerts and still-relevant snoozes; replace the rest
                if req.identifier.hasSuffix("_refill") { return false }
                if req.identifier.hasSuffix("_snooze") { return !enabled || isDone(req.content.userInfo) }
                return true
            }
            center.removePendingNotificationRequests(withIdentifiers: stale.map(\.identifier))

            // Clear delivered reminders that are fully taken (or whose meds are gone)
            var delivered: [UNNotification] = []
            center.getDeliveredNotifications { delivered = $0; wait.signal() }
            wait.wait()
            let finished = delivered.filter { isDone($0.request.content.userInfo) }
            center.removeDeliveredNotifications(withIdentifiers: finished.map(\.request.identifier))

            for req in requests {
                center.add(req) { error in
                    #if DEBUG
                    if let error { print("[StreakMed] Notification schedule error \(req.identifier): \(error)") }
                    #endif
                }
            }
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
    }

    private func oneShot(_ id: String, at date: Date, _ content: UNNotificationContent) -> UNNotificationRequest {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return .init(identifier: id, content: content,
                     trigger: UNCalendarNotificationTrigger(dateMatching: c, repeats: false))
    }

    // Banner layout (iOS controls fonts/colors, so the design is all text):
    //   Time for 3 meds · 8:00 AM
    //   🟢 Metformin · 500 mg
    //   🟣 Hydroxychloroquin… · 200 mg
    //   🔵 Lisinopril · 10 mg
    // One line per med (long names trimmed, strength dropped if the line would
    // wrap), a dot in the med's own color, max 4 lines then "+N more".
    private static let lineLimit = 30      // characters that fit one banner line
    private static let nameLimit = 18

    private func makeContent(_ items: [Slot], kind: String, lead: Int) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        let time = items.first.map { Self.timeText(minute: $0.minute) } ?? ""

        // The count lives in the title: an unlocked banner shows only ~2 body
        // lines, so "3 meds" tells you what's behind the "…" at a glance.
        let what = items.count == 1 ? "your dose" : "\(items.count) meds"
        switch (kind, lead > 0) {
        case ("r", false): content.title = "Time for \(what) · \(time)"
        case ("r", true):  content.title = "\(what.prefix(1).uppercased() + what.dropFirst()) in \(lead) min · \(time)"
        default:           content.title = items.count == 1 ? "Still need your \(time) dose"
                                                             : "Still need \(items.count) meds · \(time)"
        }

        var lines = items.map(Self.line)
        if lines.count > 4 { lines = Array(lines.prefix(3)) + ["+ \(items.count - 3) more"] }
        content.body = lines.joined(separator: "\n")

        content.categoryIdentifier = items.count == 1 ? "MEDICATION_REMINDER" : "MEDICATION_GROUP"
        content.userInfo = ["doses": items.map(\.key)]
        content.threadIdentifier = "streakmed-doses"
        content.sound = .default
        content.badge = 1
        // Dose times are exactly what Apple's time-sensitive level is
        // for — these break through Focus modes (user-revocable per app).
        content.interruptionLevel = .timeSensitive
        return content
    }

    private static func line(_ s: Slot) -> String {
        var name = (s.med.name ?? "Medication").trimmingCharacters(in: .whitespaces)
        if name.count > nameLimit { name = String(name.prefix(nameLimit - 1)).trimmingCharacters(in: .whitespaces) + "…" }
        let dot = colorDot(hex: s.med.color)
        guard s.med.dose != nil else { return "\(dot) \(name)" }
        let full = "\(dot) \(name) · \(s.med.doseLabel)"
        return full.count <= lineLimit ? full : "\(dot) \(name)"
    }

    private static func timeText(minute: Int) -> String {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        let d = Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
        return f.string(from: d)
    }

    /// Nearest colored-circle emoji to the med's color, so each line matches
    /// the med's dot in the app (banners can't show real colors).
    static func colorDot(hex: String?) -> String {
        let clean = (hex ?? "").trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard clean.count == 6, let v = UInt64(clean, radix: 16) else { return "⚪️" }
        let rgb = UIColor(red: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255,
                          blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        var h: CGFloat = 0, sat: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        rgb.getHue(&h, saturation: &sat, brightness: &b, alpha: &a)
        if b < 0.25 { return "⚫️" }
        if sat < 0.2 { return "⚪️" }
        if sat < 0.5 && b < 0.6 { return "🟤" }
        switch h * 360 {
        case ..<15:  return "🔴"
        case ..<40:  return "🟠"
        case ..<65:  return "🟡"
        case ..<170: return "🟢"
        case ..<250: return "🔵"
        case ..<330: return "🟣"
        default:     return "🔴"
        }
    }

    /// Fires a one-time refill reminder when the supply on hand drops to or below 7.
    func scheduleRefillNotification(for med: Medication, remaining: Int) {
        guard Self.remindersEnabled, let name = med.name else { return }

        let content       = UNMutableNotificationContent()
        content.title     = "Low Supply: \(name)"
        content.body      = "Only \(remaining) \(med.unitNoun(remaining)) left. Time to refill!"
        content.sound     = .default
        content.badge     = 1

        let trigger  = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let refillID = (med.notificationID ?? UUID().uuidString) + "_refill"
        let request  = UNNotificationRequest(identifier: refillID, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    /// Runs after every rebuild already queued (used to finish a background action).
    func afterPendingWork(_ work: @escaping () -> Void) {
        scheduleQueue.async { DispatchQueue.main.async(execute: work) }
    }

    // MARK: - Notification Actions

    /// Registers the long-press / lock-screen buttons. "Mark as Taken" / "Mark All
    /// Taken" log the doses in the background — no unlock, no app launch — unless
    /// StreakMed's Face ID lock is on, in which case iOS asks for Face ID first.
    /// Re-register whenever Snooze or the Face ID lock setting changes.
    func registerCategories() {
        let snoozeOn = UserDefaults.standard.bool(forKey: "snoozeEnabled")
        let locked   = UserDefaults.standard.bool(forKey: "biometricLockEnabled")
        let takeOptions: UNNotificationActionOptions = locked ? [.authenticationRequired] : []

        let snooze = UNNotificationAction(identifier: "SNOOZE", title: "Snooze 10 min", options: [])
        func category(_ id: String, takeTitle: String) -> UNNotificationCategory {
            let take = UNNotificationAction(identifier: "MARK_TAKEN", title: takeTitle, options: takeOptions)
            return UNNotificationCategory(identifier: id,
                                          actions: snoozeOn ? [take, snooze] : [take],
                                          intentIdentifiers: [], options: [])
        }
        UNUserNotificationCenter.current().setNotificationCategories([
            category("MEDICATION_REMINDER", takeTitle: "Mark as Taken"),
            category("MEDICATION_GROUP",    takeTitle: "Mark All Taken"),
        ])
    }

}

// MARK: - UNUserNotificationCenterDelegate

extension NotificationManager: UNUserNotificationCenterDelegate {
    /// Shows notification banners even when the app is open in the foreground.
    /// Without this, iOS silently drops notifications while the app is active.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }

    /// Handles a tap on a notification or one of its buttons. MARK_TAKEN runs in
    /// the background (works from the lock screen) and logs every dose listed.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        switch response.actionIdentifier {
        case "MARK_TAKEN":
            let request = response.notification.request
            let notifDate = response.notification.date
            DispatchQueue.main.async {
                // A stale banner from a previous day would log *today's* doses — skip it.
                guard Calendar.current.isDateInToday(notifDate) else { completionHandler(); return }
                let store = MedicationStore.shared
                store.refresh()   // the app may have been asleep since yesterday
                var keys = request.content.userInfo["doses"] as? [String] ?? []
                if keys.isEmpty, let legacy = self.legacyDoseKey(notificationID: request.identifier,
                                                                 in: store.medications) {
                    keys = [legacy]
                }
                store.markTaken(doseKeys: keys)
                self.afterPendingWork(completionHandler)
            }
        case "SNOOZE":
            scheduleSnooze(for: response.notification.request)
            completionHandler()
        default:
            completionHandler()
        }
    }

    /// Clones the original notification content and fires it again after 600 seconds (10 min).
    private func scheduleSnooze(for original: UNNotificationRequest) {
        let content  = original.content.mutableCopy() as! UNMutableNotificationContent
        let trigger  = UNTimeIntervalNotificationTrigger(timeInterval: 600, repeats: false)
        let snoozeID = original.identifier + "_snooze"   // unique ID so it doesn't replace the original
        let request  = UNNotificationRequest(identifier: snoozeID, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}

// MARK: - Notification names
extension Notification.Name {
    /// Posted by HomeEmptyState's "Add Medications" button to switch the root tab to Meds
    static let navigateToMeds = Notification.Name("StreakMed.navigateToMeds")
}
