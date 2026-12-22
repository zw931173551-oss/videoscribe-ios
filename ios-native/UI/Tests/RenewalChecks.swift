import Foundation

@main
enum RenewalChecks {
    private static let expiration = Date(timeIntervalSince1970: 1_797_000_000)
    private static let now = expiration.addingTimeInterval(-7 * 86_400)
    private static let legacy = RenewalSchedule.Request(identifier: "videoscribe.renewal.old", expiration: nil)
    private static let unrelated = RenewalSchedule.Request(identifier: "other.notification", expiration: nil)

    static func main() throws {
        try parsesSigningProfile()
        print("PASS signing profile: valid, missing, malformed, wrong field type and oversized")
        checksNoticeTimes()
        print("PASS fixed 48h/24h/6h times, due and expired slots skipped")
        acknowledgesCurrentCycle()
        print("PASS acknowledgement cancels pending and delivered notices and keeps the cycle silent")
        rearmsNewCycle()
        print("PASS new cycle removes old notices, schedules three new slots and avoids duplicates")
        toleratesExpirationRoundTripDrift()
        print("PASS one-second expiration tolerance keeps matching notifications without accepting another cycle")
        fallsBackToManual()
        print("PASS missing profile preserves the existing manual request and removes automatic notices")
        checksDisabledAndUnauthorized()
        print("PASS disabled and unauthorized modes keep automatic requests from being scheduled")
        checksBidirectionalAcknowledgementTolerance()
        print("PASS bidirectional tolerance rearms when switching to an earlier expiration cycle")
        checksStatusTextPrecedence()
        print("PASS statusText checks disabled state before acknowledged state")
    }

    private static func parsesSigningProfile() throws {
        func wrap(_ fields: [String: Any]) throws -> Data {
            let plist = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
            return Data([0x30, 0x82, 0xFF, 0x9F]) + plist + Data([0xFD, 0x00])
        }
        let valid = try wrap(["ExpirationDate": expiration, "CreationDate": now])
        let missingField = try wrap(["CreationDate": now])
        let wrongType = try wrap(["ExpirationDate": "2026-12-09"])
        precondition(SigningProfile.expiration(in: valid) == expiration)
        precondition(SigningProfile.expiration(in: nil) == nil)
        precondition(SigningProfile.expiration(in: Data([0xFF, 0xFD, 0x00])) == nil)
        precondition(SigningProfile.expiration(in: Data("<?xml invalid><plist><dict></plist>".utf8)) == nil)
        precondition(SigningProfile.expiration(in: missingField) == nil)
        precondition(SigningProfile.expiration(in: wrongType) == nil)
        precondition(SigningProfile.expiration(in: valid + Data(count: 2 * 1024 * 1024)) == nil)
    }

    private static func checksNoticeTimes() {
        let schedule = RenewalSchedule.slots(before: expiration, now: now)
        precondition(schedule.map(\.identifier) == ["videoscribe.renewal.auto.48h",
                                                     "videoscribe.renewal.auto.24h",
                                                     "videoscribe.renewal.auto.6h"])
        precondition(schedule.map { expiration.timeIntervalSince($0.fireDate) } == [172_800, 86_400, 21_600])
        precondition(RenewalSchedule.slots(before: expiration, now: expiration - 172_800).map(\.hours) == [24, 6])
        precondition(RenewalSchedule.slots(before: expiration, now: expiration - 86_400).map(\.hours) == [6])
        precondition(RenewalSchedule.slots(before: expiration, now: expiration - 21_600).isEmpty)
        precondition(RenewalSchedule.slots(before: expiration, now: expiration + 60).isEmpty)
    }

    private static func acknowledgesCurrentCycle() {
        let pending = [request(24), request(6), unrelated]
        let delivered = [request(48), unrelated]
        let afterFirstNotice = expiration - 47 * 3_600
        let stopped = RenewalSchedule.plan(expiration: expiration, acknowledgedExpiration: expiration,
                                           enabled: true, authorized: true, now: afterFirstNotice,
                                           pending: pending, delivered: delivered)
        precondition(stopped.isAcknowledged)
        precondition(stopped.removePending == [request(24).identifier, request(6).identifier])
        precondition(stopped.removeDelivered == [request(48).identifier])
        precondition(stopped.add.isEmpty)
        let reopened = RenewalSchedule.plan(expiration: expiration, acknowledgedExpiration: expiration,
                                            enabled: true, authorized: true, now: afterFirstNotice,
                                            pending: [], delivered: [])
        precondition(reopened.isAcknowledged && reopened.add.isEmpty)
    }

    private static func rearmsNewCycle() {
        let next = expiration + 7 * 86_400
        let pending = [request(24), request(6), legacy, unrelated]
        let delivered = [request(48), legacy, unrelated]
        let renewed = RenewalSchedule.plan(expiration: next, acknowledgedExpiration: expiration,
                                           enabled: true, authorized: true, now: expiration - 23 * 3_600,
                                           pending: pending, delivered: delivered)
        precondition(!renewed.isAcknowledged)
        precondition(renewed.removePending == [request(24).identifier, request(6).identifier, legacy.identifier])
        precondition(renewed.removeDelivered == [request(48).identifier, legacy.identifier])
        precondition(renewed.add.map(\.hours) == [48, 24, 6])
        precondition(renewed.add.first?.fireDate == next - 48 * 3_600)
        precondition(RenewalSchedule.isAcknowledged(expiration + 60, by: expiration))
        precondition(!RenewalSchedule.isAcknowledged(expiration + 61, by: expiration))

        let alreadyScheduled = [request(48, next), request(24, next), request(6, next)]
        let reopened = RenewalSchedule.plan(expiration: next, acknowledgedExpiration: nil,
                                            enabled: true, authorized: true, now: expiration,
                                            pending: alreadyScheduled, delivered: [])
        precondition(reopened.add.isEmpty && reopened.removePending.isEmpty)
    }

    private static func fallsBackToManual() {
        let manual = RenewalSchedule.plan(expiration: nil, acknowledgedExpiration: expiration,
                                          enabled: true, authorized: true, now: now,
                                          pending: [legacy, request(6)], delivered: [legacy, request(48)])
        precondition(manual.isManual && !manual.isAcknowledged && manual.add.isEmpty)
        precondition(manual.removePending == [request(6).identifier])
        precondition(manual.removeDelivered == [request(48).identifier])
    }

    private static func toleratesExpirationRoundTripDrift() {
        let rounded = Date(timeIntervalSince1970: expiration.timeIntervalSince1970.nextUp)
        let plan = RenewalSchedule.plan(expiration: expiration, acknowledgedExpiration: nil,
                                        enabled: true, authorized: true, now: now,
                                        pending: [request(48, rounded), request(24, expiration + 1),
                                                  request(6, expiration + 1.001)],
                                        delivered: [request(48, expiration - 1), request(24, expiration - 1.001)])
        precondition(plan.add.map(\.hours) == [6], "Only a timestamp outside the tolerance should be rescheduled")
        precondition(plan.removePending == [request(6).identifier])
        precondition(plan.removeDelivered == [request(24).identifier])
    }

    private static func checksDisabledAndUnauthorized() {
        for (enabled, authorized) in [(false, true), (true, false)] {
            let plan = RenewalSchedule.plan(expiration: expiration, acknowledgedExpiration: nil,
                                            enabled: enabled, authorized: authorized, now: now,
                                            pending: [request(6)], delivered: [])
            precondition(plan.removePending == [request(6).identifier] && plan.add.isEmpty)
        }
    }

    private static func checksBidirectionalAcknowledgementTolerance() {
        precondition(RenewalSchedule.isAcknowledged(expiration - 60, by: expiration))
        precondition(!RenewalSchedule.isAcknowledged(expiration - 61, by: expiration))
        let longCycle = expiration + 30 * 86_400
        precondition(!RenewalSchedule.isAcknowledged(expiration, by: longCycle))
        let switchedTo7Day = RenewalSchedule.plan(expiration: expiration, acknowledgedExpiration: longCycle,
                                                  enabled: true, authorized: true, now: now,
                                                  pending: [], delivered: [])
        precondition(!switchedTo7Day.isAcknowledged)
        precondition(switchedTo7Day.add.map(\.hours) == [48, 24, 6])
    }

    private static func checksStatusTextPrecedence() {
        precondition(RenewalSchedule.statusText(isEnabled: false, isAcknowledged: true, authorized: true,
                                                isExpired: false, scheduledCount: 0, totalSlots: 3,
                                                alertsDisabled: false) == "")
        precondition(RenewalSchedule.statusText(isEnabled: true, isAcknowledged: true, authorized: true,
                                                isExpired: false, scheduledCount: 0, totalSlots: 3,
                                                alertsDisabled: false) == "本轮提醒已停止。检测到新签名后会自动恢复。")
        precondition(RenewalSchedule.statusText(isEnabled: true, isAcknowledged: false, authorized: false,
                                                isExpired: false, scheduledCount: 0, totalSlots: 3,
                                                alertsDisabled: false) == "请允许系统通知，以接收到期提醒。")
        precondition(RenewalSchedule.statusText(isEnabled: true, isAcknowledged: false, authorized: true,
                                                isExpired: true, scheduledCount: 0, totalSlots: 0,
                                                alertsDisabled: false) == "当前签名已到期。")
        precondition(RenewalSchedule.statusText(isEnabled: true, isAcknowledged: false, authorized: true,
                                                isExpired: false, scheduledCount: 2, totalSlots: 2,
                                                alertsDisabled: false) == "已设置 2 档提醒。")
    }

    private static func request(_ hours: Int, _ cycle: Date = expiration) -> RenewalSchedule.Request {
        RenewalSchedule.Request(identifier: RenewalSchedule.identifier(hours), expiration: cycle)
    }
}
