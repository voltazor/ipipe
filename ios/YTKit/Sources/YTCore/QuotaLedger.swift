import Foundation

/// Local count of YouTube Data API units spent today. Google resets the quota at midnight Pacific Time.
/// The count is an estimate (Google's own number is only visible in the Cloud console), kept slightly
/// pessimistic: a request is counted when it is sent, whether or not it succeeds.
public final class QuotaLedger: Sendable {
    public static let dailyLimit = 10_000

    private let store: Store
    private let now: @Sendable () -> Date

    public init(store: Store, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    public var usedToday: Int {
        min((try? store.quotaUnits(day: Self.pacificDay(now()))) ?? 0, Self.dailyLimit)
    }

    public var remaining: Int { Self.dailyLimit - usedToday }

    public func record(_ units: Int) {
        try? store.addQuotaUnits(units, day: Self.pacificDay(now()))
    }

    /// Google said the quota is gone, so whatever was counted locally was too low.
    public func markExhausted() {
        record(remaining)
    }

    /// When the quota resets next.
    public var nextReset: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.pacific
        return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now()))!
    }

    private static let pacific = TimeZone(identifier: "America/Los_Angeles")!

    static func pacificDay(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = pacific
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }
}
