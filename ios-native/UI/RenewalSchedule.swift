import Foundation

enum SigningProfile {
    private static let maximumSize = 2 * 1024 * 1024

    static func expiration(in bundle: Bundle = .main) -> Date? {
        let url = bundle.bundleURL.appendingPathComponent("embedded.mobileprovision")
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        return expiration(in: try? file.read(upToCount: maximumSize))
    }

    static func expiration(in data: Data?) -> Date? {
        // The CMS envelope contains an XML plist. Only consume its public expiration field.
        guard let data, data.count < maximumSize,
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound],
                                                                       options: [], format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }
}

enum RenewalSchedule {
    static let legacyIdentifier = "videoscribe.renewal"
    static let automaticPrefix = legacyIdentifier + ".auto."
    static let category = "videoscribe.renewal.cycle"
    static let acknowledgeAction = "videoscribe.renewal.acknowledge"
    static let expirationKey = "expirationDate"
    static let hoursBeforeExpiration = [48, 24, 6]
    static let automaticIdentifiers = hoursBeforeExpiration.map(identifier)

    struct Slot: Equatable {
        let hours: Int
        let fireDate: Date
        var identifier: String { RenewalSchedule.identifier(hours) }
    }

    struct Request {
        let identifier: String
        let expiration: Date?
    }

    struct Plan {
        let isManual: Bool
        let isAcknowledged: Bool
        let removePending: [String]
        let removeDelivered: [String]
        let add: [Slot]
    }

    static func identifier(_ hours: Int) -> String { "\(automaticPrefix)\(hours)h" }

    static func isRenewal(_ identifier: String) -> Bool {
        identifier == legacyIdentifier || identifier.hasPrefix(legacyIdentifier + ".")
    }

    static func sameExpiration(_ first: Date?, _ second: Date?) -> Bool {
        guard let first, let second else { return first == nil && second == nil }
        return abs(first.timeIntervalSince(second)) <= 1.0
    }

    static func isAcknowledged(_ expiration: Date, by acknowledgedExpiration: Date?) -> Bool {
        guard let acknowledgedExpiration else { return false }
        return abs(expiration.timeIntervalSince(acknowledgedExpiration)) <= 60
    }

    static func statusText(isEnabled: Bool,
                           isAcknowledged: Bool,
                           authorized: Bool,
                           isExpired: Bool,
                           scheduledCount: Int,
                           totalSlots: Int,
                           alertsDisabled: Bool) -> String {
        if !isEnabled {
            return ""
        }
        if isAcknowledged {
            return "本轮提醒已停止。检测到新签名后会自动恢复。"
        }
        if !authorized {
            return "请允许系统通知，以接收到期提醒。"
        }
        if isExpired {
            return "当前签名已到期。"
        }
        if scheduledCount < totalSlots {
            return "本轮已设置 \(scheduledCount) 档提醒。打开应用时会重试其余档位。"
        }
        if scheduledCount == 0 {
            return "本轮最后一个提醒时间已过。"
        }
        if alertsDisabled {
            return "已设置 \(scheduledCount) 档提醒，请在通知中心查看。"
        }
        return "已设置 \(scheduledCount) 档提醒。"
    }

    static func slots(before expiration: Date, now: Date) -> [Slot] {
        hoursBeforeExpiration.compactMap { hours in
            let fireDate = expiration.addingTimeInterval(-Double(hours) * 3_600)
            return fireDate > now ? Slot(hours: hours, fireDate: fireDate) : nil
        }
    }

    static func plan(expiration: Date?, acknowledgedExpiration: Date?, enabled: Bool, authorized: Bool,
                     now: Date, pending: [Request], delivered: [Request]) -> Plan {
        let isAcknowledged = expiration.map { Self.isAcknowledged($0, by: acknowledgedExpiration) } ?? false
        let slots = enabled && authorized && !isAcknowledged
            ? expiration.map { Self.slots(before: $0, now: now) } ?? [] : []

        func matchesCycle(_ request: Request) -> Bool {
            expiration != nil && sameExpiration(request.expiration, expiration)
        }

        func shouldRemoveLegacy(_ request: Request) -> Bool {
            expiration != nil && isRenewal(request.identifier)
        }

        let removePending = pending.filter { request in
            guard request.identifier.hasPrefix(automaticPrefix) else { return shouldRemoveLegacy(request) }
            return !matchesCycle(request) || !slots.contains { $0.identifier == request.identifier }
        }.map(\.identifier)
        let removeDelivered = delivered.filter { request in
            guard request.identifier.hasPrefix(automaticPrefix) else { return shouldRemoveLegacy(request) }
            return !enabled || isAcknowledged || !matchesCycle(request)
        }.map(\.identifier)
        let add = slots.filter { slot in
            !pending.contains { $0.identifier == slot.identifier && matchesCycle($0) }
        }
        return Plan(isManual: expiration == nil, isAcknowledged: isAcknowledged,
                    removePending: removePending, removeDelivered: removeDelivered, add: add)
    }
}
