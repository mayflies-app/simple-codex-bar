import Foundation

/// Polls successful readings at least every five minutes so quiet accounts can detect resumed usage.
/// Uses only observed usage, never timestamps, cached failures or missing values as zero.
struct AdaptiveRefreshPolicy {
    private(set) var interval: RefreshInterval = .fiveMinutes
    // Keep scheduling baselines across partial responses; never synthesize displayed usage.
    private var previousWindows: [String: (used: Double?, limit: Double?, percent: Double)] = [:]
    private var previousBalance: Double?
    private var failures = 0

    /// Successful reset-time samples update comparisons without changing cadence or failure backoff.
    mutating func recordSupplemental(snapshot: UsageSnapshot) {
        for window in snapshot.windows {
            previousWindows[window.id] = (window.usedAmount, window.limitAmount, window.usedPercent)
        }
        if let balance = snapshot.credits?.balance { previousBalance = balance }
    }

    mutating func record(snapshot: UsageSnapshot?) {
        guard let snapshot else {
            failures = min(3, failures + 1)
            let backoff: RefreshInterval = failures == 1 ? .fiveMinutes : failures == 2 ? .fifteenMinutes : .thirtyMinutes
            if backoff.rawValue > interval.rawValue { interval = backoff }
            return
        }
        let recovering = failures > 0
        failures = 0
        var consumed: Bool?
        for window in snapshot.windows {
            guard let old = previousWindows[window.id] else { continue }
            // Raw counters distinguish consumption from quota changes, including above 100%.
            if let used = window.usedAmount, let oldUsed = old.used {
                consumed = used > oldUsed
            } else if window.limitAmount == old.limit {
                consumed = window.usedPercent > old.percent
            }
            if consumed == true { break }
        }
        if consumed != true, let balance = snapshot.credits?.balance, let oldBalance = previousBalance {
            consumed = balance < oldBalance
        }
        recordSupplemental(snapshot: snapshot)
        if consumed == true { interval = .oneMinute }
        else if consumed == false && !recovering && interval == .oneMinute { interval = .twoMinutes }
        else { interval = .fiveMinutes }
    }
}
