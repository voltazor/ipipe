import Foundation

/// The list of recent search queries: newest first, no duplicates, bounded.
public enum RecentSearches {
    public static let limit = 15

    /// Puts `query` at the front. A query that differs only in case or surrounding spaces replaces the old entry.
    public static func adding(_ query: String, to list: [String]) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return list }
        return Array(([trimmed] + removing(trimmed, from: list)).prefix(limit))
    }

    public static func removing(_ query: String, from list: [String]) -> [String] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return list.filter { $0.lowercased() != key }
    }
}
