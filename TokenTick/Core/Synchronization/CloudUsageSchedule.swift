import Foundation

public struct CloudUsageSchedule: Sendable {
    // Beijing 14:00 and 22:00, independent of the Mac's time zone.
    private static let minutesUTC = [6 * 60, 14 * 60]
    private var lastAttempt: [String: Int] = [:]

    public init() {}

    public static func nextCheck(after now: Date) -> Date {
        let minute = Int(now.timeIntervalSince1970 / 60)
        let day = minute / 1440 * 1440
        let next = minutesUTC.first { day + $0 > minute } ?? (1440 + minutesUTC[0])
        return Date(timeIntervalSince1970: TimeInterval((day + next) * 60))
    }

    /// The first confirmed login after launch or opt-in runs once. Missed checks are not replayed.
    public mutating func beginIfDue(accountID: String, now: Date) -> Bool {
        let minute = Int(now.timeIntervalSince1970 / 60)
        if let last = lastAttempt[accountID] {
            guard Self.minutesUTC.contains(minute % 1440), minute - last >= 8 * 60 else { return false }
        }
        lastAttempt[accountID] = minute
        return true
    }
}
