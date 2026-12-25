import Foundation

/// Pure, single-pass filtering of an already-sorted `AgentList.rows` for the Agents search
/// box. Keeping this in `HerdrKit` lets search avoid rebuilding `AgentList` / `AgentFolderLayout`
/// on every keystroke and lets unit tests prove memoisation and filtering behaviour on Linux.
public struct AgentRosterSearch: Equatable, Sendable {
    public struct Entry: Equatable, Identifiable, Sendable {
        public let row: AgentRow
        public let starred: Bool
        public var id: String { row.id }

        public init(row: AgentRow, starred: Bool = false) {
            self.row = row
            self.starred = starred
        }
    }

    /// True when `row` matches `query` against display name, raw daemon name (peer alias),
    /// or stripped terminal title, case-insensitively.
    public static func matches(_ row: AgentRow, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let info = row.info
        if info.displayName.localizedCaseInsensitiveContains(query) { return true }
        // The raw name still carries the peer's alias; keep searching it so typing a
        // profile id (or the alias shown before labels landed) still finds that machine's
        // agents.
        if let name = info.name, name.localizedCaseInsensitiveContains(query) { return true }
        if let title = info.terminalTitleStripped, title.localizedCaseInsensitiveContains(query) {
            return true
        }
        return false
    }

    /// Filters already-ordered `AgentList.rows` in one O(N) pass, preserving `AgentList`
    /// priority order (`needsYou` -> `working` -> `stopped` -> `unrecognised` -> `idle`), with
    /// starred agents first within their state via `AgentFolderLayout.starredFirst(_:stars:)`.
    public static func filter(
        rows: [AgentRow],
        stars: Set<String> = [],
        query: String
    ) -> [Entry] {
        guard !query.isEmpty else { return [] }
        var out: [Entry] = []
        out.reserveCapacity(min(rows.count, 32))
        var groupMatches: [AgentRow] = []
        var group: AgentGroup?
        func flushGroup() {
            guard !groupMatches.isEmpty else { return }
            for row in AgentFolderLayout.starredFirst(groupMatches, stars: stars) {
                out.append(Entry(row: row, starred: AgentFolderLayout.isStarred(row, stars: stars)))
            }
            groupMatches.removeAll(keepingCapacity: true)
        }
        for row in rows where matches(row, query: query) {
            if row.group != group {
                flushGroup()
                group = row.group
            }
            groupMatches.append(row)
        }
        flushGroup()
        return out
    }
}

/// Memoises `AgentRosterSearch.filter` across unchanged `(rows, stars, query)` inputs so
/// repeated view reads never re-filter the roster.
public struct AgentRosterSearchMemo: Equatable, Sendable {
    public private(set) var lastQuery: String = ""
    public private(set) var results: [AgentRosterSearch.Entry] = []
    public private(set) var filterCount: Int = 0

    private var lastRows: [AgentRow] = []
    private var lastStars: Set<String> = []

    public init() {}

    /// Updates `results` for `(rows, stars, query)`. Returns `true` when filtering actually
    /// ran (cache miss for a non-empty query), `false` on a cache hit or empty query.
    @discardableResult
    public mutating func update(
        rows: [AgentRow],
        stars: Set<String> = [],
        query: String
    ) -> Bool {
        if query.isEmpty {
            clear()
            return false
        }
        if query == lastQuery && rows == lastRows && stars == lastStars {
            return false
        }
        results = AgentRosterSearch.filter(rows: rows, stars: stars, query: query)
        lastQuery = query
        lastRows = rows
        lastStars = stars
        filterCount += 1
        return true
    }

    /// Clears cached search results without incrementing `filterCount`.
    public mutating func clear() {
        lastQuery = ""
        lastRows = []
        lastStars = []
        results = []
    }
}
