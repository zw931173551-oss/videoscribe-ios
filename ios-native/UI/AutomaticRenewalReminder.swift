import Combine
import Foundation
import UserNotifications

@MainActor
final class AutomaticRenewalReminder: ObservableObject {
    static let shared = AutomaticRenewalReminder()

    @Published private(set) var expiration = readExpiration()
    @Published private(set) var isEnabled = UserDefaults.standard.bool(forKey: enabledKey)
    @Published private(set) var status = ""
    @Published private(set) var permissionBlocked = false
    @Published private(set) var acknowledgedExpiration = UserDefaults.standard.object(forKey: acknowledgedKey) as? Date

    private static let enabledKey = "renewal.automaticEnabled"
    private static let observedKey = "renewal.lastObservedExpirationDate"
    private static let acknowledgedKey = "renewal.acknowledgedExpirationDate"
    private let defaults = UserDefaults.standard
    private let center = UNUserNotificationCenter.current()
    private var reconciliation: Task<Void, Never>?

    var isAcknowledged: Bool {
        expiration.map { RenewalSchedule.isAcknowledged($0, by: acknowledgedExpiration) } ?? false
    }

    static func registerNotificationCategory(on center: UNUserNotificationCenter) {
        let action = UNNotificationAction(identifier: RenewalSchedule.acknowledgeAction,
                                          title: "已完成续签（本轮不再提醒）", options: [])
        let category = UNNotificationCategory(identifier: RenewalSchedule.category, actions: [action],
                                              intentIdentifiers: [], options: [])
        center.setNotificationCategories([category])
    }

    func setEnabled(_ enabled: Bool) async {
        saveEnabled(enabled)
        if !enabled {
            clearAutomaticNotifications()
        }
        await enqueue {
            if self.isEnabled {
                _ = try? await self.center.requestAuthorization(options: [.alert, .sound])
            } else {
                self.clearAutomaticNotifications()
            }
        }
    }

    func acknowledge(_ notifiedExpiration: Date) async {
        await enqueue {
            self.readCurrentCycle()
            let knownExpiration = self.expiration ?? self.defaults.object(forKey: Self.observedKey) as? Date
            // Fixed notification IDs are reused. An action on an old banner must never silence its successor.
            if let knownExpiration, RenewalSchedule.sameExpiration(notifiedExpiration, knownExpiration) {
                self.acknowledgedExpiration = knownExpiration
                self.defaults.set(knownExpiration, forKey: Self.acknowledgedKey)
                self.clearAutomaticNotifications()
            }
        }
    }

    func restoreCurrentCycle() {
        acknowledgedExpiration = nil
        defaults.removeObject(forKey: Self.acknowledgedKey)
        Task { @MainActor in
            await enqueue {
                self.acknowledgedExpiration = nil
                self.defaults.removeObject(forKey: Self.acknowledgedKey)
            }
        }
    }

    func canPresent(identifier: String, expiration notifiedExpiration: Date?) -> Bool {
        guard let notifiedExpiration, RenewalSchedule.automaticIdentifiers.contains(identifier) else { return false }
        return canSchedule(notifiedExpiration)
    }

    func refresh() async {
        await enqueue()
    }

    private func enqueue(_ action: @escaping @MainActor () async -> Void = {}) async {
        // Serialize cycle reads, mutations, and notification additions in one FIFO chain.
        let previous = reconciliation
        let next = Task { @MainActor in
            await previous?.value
            await action()
            self.readCurrentCycle()
            await self.reconcileNotifications()
        }
        reconciliation = next
        await next.value
    }

    private static func readExpiration() -> Date? {
        #if DEBUG && targetEnvironment(simulator)
        if let fixture = ProcessInfo.processInfo.environment["VIDEO_SCRIBE_UITEST_EXPIRATION"],
           let timestamp = TimeInterval(fixture), timestamp.isFinite {
            return Date(timeIntervalSince1970: timestamp)
        }
        #endif
        return SigningProfile.expiration()
    }

    private func readCurrentCycle() {
        let current = Self.readExpiration()
        if !RenewalSchedule.sameExpiration(expiration, current) { expiration = current }
        guard let current else { return }
        if !RenewalSchedule.sameExpiration(current, defaults.object(forKey: Self.observedKey) as? Date) {
            clearAutomaticNotifications()
            defaults.set(current, forKey: Self.observedKey)
        }
        if let acknowledgedExpiration, !RenewalSchedule.isAcknowledged(current, by: acknowledgedExpiration) {
            self.acknowledgedExpiration = nil
            defaults.removeObject(forKey: Self.acknowledgedKey)
        }
    }

    private func saveEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledKey)
    }

    private func clearAutomaticNotifications() {
        let identifiers = RenewalSchedule.automaticIdentifiers
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    private func canSchedule(_ scheduledExpiration: Date) -> Bool {
        RenewalSchedule.sameExpiration(expiration, scheduledExpiration) &&
            scheduledExpiration > Date() && isEnabled && !isAcknowledged
    }

    private func reconcileNotifications() async {
        let settings = await center.notificationSettings()
        let pending = await center.pendingNotificationRequests().map(Self.scheduleRequest)
        let delivered = await center.deliveredNotifications().map { Self.scheduleRequest($0.request) }
        let authorized = [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
        let now = Date()
        let current = expiration

        // Upgrade a still-active legacy reminder. A date restored from backup alone is not permission to schedule.
        if current != nil, defaults.object(forKey: Self.enabledKey) == nil,
           defaults.double(forKey: "renewalReminderDate") > now.timeIntervalSince1970 {
            let legacyID = defaults.string(forKey: "renewalReminderRequestID") ?? RenewalSchedule.legacyIdentifier
            if RenewalSchedule.isRenewal(legacyID), !legacyID.hasPrefix(RenewalSchedule.automaticPrefix),
               pending.contains(where: { $0.identifier == legacyID }) {
                saveEnabled(true)
            }
        }

        let plan = RenewalSchedule.plan(expiration: current, acknowledgedExpiration: acknowledgedExpiration,
                                        enabled: isEnabled, authorized: authorized, now: now,
                                        pending: pending, delivered: delivered)
        if !plan.removePending.isEmpty { center.removePendingNotificationRequests(withIdentifiers: plan.removePending) }
        if !plan.removeDelivered.isEmpty { center.removeDeliveredNotifications(withIdentifiers: plan.removeDelivered) }
        guard !plan.isManual, let current else {
            permissionBlocked = false
            status = ""
            return
        }

        permissionBlocked = settings.authorizationStatus == .denied
        if !isEnabled || plan.isAcknowledged || !authorized || current <= now {
            status = RenewalSchedule.statusText(
                isEnabled: isEnabled,
                isAcknowledged: plan.isAcknowledged,
                authorized: authorized,
                isExpired: current <= now,
                scheduledCount: 0,
                totalSlots: 0,
                alertsDisabled: settings.alertSetting == .disabled
            )
        } else {
            for slot in plan.add where slot.fireDate > Date() {
                guard canSchedule(current) else { return }
                do {
                    try await center.add(Self.notification(for: slot, expiration: current))
                    guard canSchedule(current) else {
                        center.removePendingNotificationRequests(withIdentifiers: [slot.identifier])
                        center.removeDeliveredNotifications(withIdentifiers: [slot.identifier])
                        return
                    }
                } catch {
                    // Verify registration below so another slot can still succeed.
                }
            }
            let registered = plan.add.isEmpty ? pending : await center.pendingNotificationRequests().map(Self.scheduleRequest)
            guard canSchedule(current) else { return }
            let slots = RenewalSchedule.slots(before: current, now: Date())
            let count = slots.filter { slot in
                registered.contains { $0.identifier == slot.identifier && RenewalSchedule.sameExpiration($0.expiration, current) }
            }.count
            status = RenewalSchedule.statusText(
                isEnabled: isEnabled,
                isAcknowledged: false,
                authorized: authorized,
                isExpired: false,
                scheduledCount: count,
                totalSlots: slots.count,
                alertsDisabled: settings.alertSetting == .disabled
            )
        }
    }

    private static func scheduleRequest(_ request: UNNotificationRequest) -> RenewalSchedule.Request {
        .init(identifier: request.identifier, expiration: notificationExpiration(request.content.userInfo))
    }

    nonisolated static func notificationExpiration(_ userInfo: [AnyHashable: Any]) -> Date? {
        guard let timestamp = userInfo[RenewalSchedule.expirationKey] as? TimeInterval, timestamp.isFinite else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    private static func notification(for slot: RenewalSchedule.Slot, expiration: Date) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "自媒体助手续签提醒"
        content.body = "签名将在约 \(slot.hours) 小时后到期。请打开 SideStore 刷新自媒体助手。"
        content.sound = .default
        content.categoryIdentifier = RenewalSchedule.category
        content.userInfo = [RenewalSchedule.expirationKey: expiration.timeIntervalSince1970]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: slot.fireDate)
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        return UNNotificationRequest(identifier: slot.identifier, content: content, trigger: trigger)
    }
}
