import Foundation

/// Schedule triggers only; scans, prices, and API calls use the shared synchronization entry point.
public struct AutomaticSyncSchedule: Sendable {
    private let startup: Date
    private var lastRemoteStart: Date?
    private var lastRolloutActivity: Date?
    private var limitLogDeferral: Date?
    private var limitResets: [Date] = []
    private var resetRetry: (boundaries: ClosedRange<Date>, due: Date)?
    private var loginRefreshDue: Date?
    private var localAllowed: Date
    private var changedAt: Date?
    private var menuRefreshRequested = false
    private var lastLocalStart: Date?
    private var isActive = true
    private var quietUntil = Date.distantPast
    private var watcherAvailable = true

    public init(now: Date = Date()) {
        startup = now; changedAt = now; localAllowed = now
    }

    public func nextCheck(now: Date = Date()) -> Date {
        min(remoteCheck(now: now), limitCheck, localDue)
    }

    private func remoteCheck(now: Date) -> Date {
        guard let lastRemoteStart else { return max(quietUntil, startup) }
        let idleDeadline = lastRemoteStart.addingTimeInterval(1800)
        guard hasRecentActivity(now) else {
            return max(quietUntil, idleDeadline)
        }
        let activeDeadline = max(lastRemoteStart.addingTimeInterval(300), limitLogDeferral ?? .distantPast)
        return max(quietUntil, min(activeDeadline, idleDeadline))
    }

    private func hasRecentActivity(_ now: Date) -> Bool {
        guard let lastRolloutActivity else { return false }
        return (0...300).contains(now.timeIntervalSince(lastRolloutActivity))
    }

    private var nextReset: Date {
        limitResets.filter { $0 > (lastRemoteStart ?? .distantPast) }.min() ?? .distantFuture
    }

    private var limitCheck: Date {
        max(quietUntil, min(loginRefreshDue ?? .distantFuture, nextReset, resetRetry?.due ?? .distantFuture))
    }

    private var localDue: Date {
        max(menuRefreshRequested ? quietUntil : localAllowed, changedAt ?? .distantFuture)
    }

    @discardableResult public mutating func menuOpened(now: Date = Date()) -> Bool {
        guard let changedAt else { return false }
        menuRefreshRequested = true
        self.changedAt = min(changedAt, now)
        return true
    }

    public mutating func logsChanged(now: Date = Date()) {
        guard watcherAvailable else { return }
        // Anchor coalescing to the first event so continuous writes cannot postpone scans indefinitely.
        changedAt = min(changedAt ?? .distantFuture, now.addingTimeInterval(2))
    }

    public mutating func rolloutActivity(at date: Date = Date()) {
        lastRolloutActivity = max(lastRolloutActivity ?? .distantPast, date)
    }

    public mutating func applicationActive(_ active: Bool) {
        isActive = active
        if let lastLocalStart {
            localAllowed = max(quietUntil, lastLocalStart.addingTimeInterval(active ? 60 : 300))
        }
    }

    public mutating func watcherAvailable(_ available: Bool) {
        watcherAvailable = available
        if !available { changedAt = nil; menuRefreshRequested = false }
    }

    public mutating func takeDueScope(now: Date = Date()) -> SynchronizationScope? {
        takeDueSync(now: now)?.scope
    }

    public mutating func takeDueSync(now: Date = Date()) -> (scope: SynchronizationScope, trigger: String)? {
        let scope: SynchronizationScope
        let trigger: String
        if now >= remoteCheck(now: now) {
            scope = now >= localDue ? .all : .remote
            if lastRemoteStart == nil { trigger = "startup" }
            else { trigger = hasRecentActivity(now) ? "active" : "idle" }
        } else if now >= limitCheck {
            scope = .api
            if let loginRefreshDue, now >= loginRefreshDue { trigger = "login" }
            else if now >= nextReset { trigger = "reset" }
            else { trigger = "reset_retry" }
        } else if now >= localDue {
            scope = .local
            trigger = menuRefreshRequested ? "menu" : "files"
        } else {
            return nil
        }
        started(scope, now: now)
        return (scope, trigger)
    }

    public mutating func started(_ scope: SynchronizationScope, now: Date = Date()) {
        if scope == .all || scope == .local {
            lastLocalStart = now
            localAllowed = now.addingTimeInterval(isActive ? 60 : 300)
            changedAt = nil
            menuRefreshRequested = false
        }
        if scope == .all || scope == .api || scope == .remote {
            // A wake check can cover both resets. Only newly due windows qualify for a retry.
            let boundary = nextReset
            if now >= boundary {
                resetRetry = (boundary...now, now.addingTimeInterval(300))
            } else if let resetRetry, now >= resetRetry.due {
                self.resetRetry = nil
            }
            lastRemoteStart = now
            limitLogDeferral = nil
            loginRefreshDue = nil
        }
    }

    public mutating func confirmedLimits(_ snapshot: CurrentLimitSnapshot?) {
        // A log can update usage within a window but only the API sets the reset boundaries.
        limitResets = snapshot?.windows.compactMap { window in
            guard window.limitID == "codex", window.durationMinutes == 300 || window.durationMinutes == 10_080,
                  let reset = window.resetsAt else { return nil }
            return Date(timeIntervalSince1970: Double(reset))
        } ?? []
        if let resetRetry, !limitResets.contains(where: resetRetry.boundaries.contains) {
            self.resetRetry = nil
        }
    }

    public mutating func loginChanged(now: Date = Date()) {
        limitResets = []
        resetRetry = nil
        limitLogDeferral = nil
        loginRefreshDue = now
    }

    public mutating func acceptedLog(observedAt: Date, now: Date = Date()) {
        guard observedAt <= now, now.timeIntervalSince(observedAt) <= 300,
              limitResets.allSatisfy({ $0 > now }) else { return }
        let previous = remoteCheck(now: now)
        limitLogDeferral = max(limitLogDeferral ?? .distantPast, observedAt.addingTimeInterval(300))
        let due = remoteCheck(now: now)
        if due > previous {
            ActivityLog.record("schedule.limits", result: "deferred", reason: "fresh_log",
                               durationMS: Int(due.timeIntervalSince(now) * 1000))
        }
    }

    public mutating func cancelled(now: Date = Date()) {
        changedAt = nil
        menuRefreshRequested = false
        quietUntil = now.addingTimeInterval(60)
        localAllowed = max(localAllowed, quietUntil)
    }
}
