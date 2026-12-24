import Foundation
import SQLite3
#if os(iOS) && !STATISTICS_CHECK
import CryptoKit
import SwiftUI
import Combine
import UIKit
#endif

// The key is the reader's local civil day at the time of reading. Moving to
// another time zone later must not move yesterday's minutes into a new date.
enum ReadingPeriod: String, CaseIterable {
    case day = "日", week = "周", month = "月", year = "年", all = "总"

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    var component: Calendar.Component {
        switch self {
        case .day, .all: return .day
        case .week: return .weekOfYear
        case .month: return .month
        case .year: return .year
        }
    }

    static func key(_ date: Date, _ calendar: Calendar = ReadingPeriod.calendar) -> Int {
        let d = calendar.dateComponents([.year, .month, .day], from: date)
        return (d.year ?? 0) * 10000 + (d.month ?? 0) * 100 + (d.day ?? 0)
    }

    func days(_ date: Date, in calendar: Calendar = ReadingPeriod.calendar) -> Range<Int> {
        if self == .all { return 0..<Int.max }
        guard let span = calendar.dateInterval(of: component, for: date) else { return 0..<0 }
        return Self.key(span.start, calendar)..<Self.key(span.end, calendar)
    }
}

struct TrendPoint {
    let key: Int
    let label: String
    let milliseconds: Int
}

extension ReadingPeriod {
    // The current period always follows today, not the first day of its range.
    func shifted(_ date: Date, by step: Int, today: Date, calendar: Calendar = ReadingPeriod.calendar) -> Date? {
        guard self != .all, let start = calendar.dateInterval(of: component, for: date)?.start,
              let next = calendar.date(byAdding: component, value: step, to: start),
              next < today, !days(next, in: calendar).contains(Self.key(today, calendar)) else { return nil }
        return next
    }

    var divisor: Int {
        switch self {
        case .all: return 10_000
        case .year: return 100
        default: return 1
        }
    }

    func points(_ date: Date, values: [Int: Int], calendar: Calendar = ReadingPeriod.calendar) -> [TrendPoint] {
        let range = days(date, in: calendar)
        func point(_ key: Int, _ label: String) -> TrendPoint {
            TrendPoint(key: key, label: label, milliseconds: values[key, default: 0])
        }
        switch self {
        case .day: return []
        case .week:
            guard let monday = calendar.dateInterval(of: .weekOfYear, for: date)?.start else { return [] }
            return ["周一","周二","周三","周四","周五","周六","周日"].enumerated().compactMap { index, label in
                guard let day = calendar.date(byAdding: .day, value: index, to: monday) else { return nil }
                return point(Self.key(day, calendar), label)
            }
        case .month:
            let count = calendar.range(of: .day, in: .month, for: date)?.count ?? 0
            return (0..<count).map { point(range.lowerBound + $0, String($0 + 1)) }
        case .year:
            let year = calendar.component(.year, from: date)
            return (1...12).map { point(year * 100 + $0, String($0)) }
        case .all:
            let current = calendar.component(.year, from: date)
            let from = values.keys.min() ?? current
            let to = max(current, values.keys.max() ?? current)
            return (from...to).map { point($0, String($0)) }
        }
    }
}

extension ReadingTotals {
    var amount: String {
        if milliseconds == 0 { return "0" }
        if milliseconds < 1_000 { return "<1" }
        return String(minutes == 0 ? seconds : minutes)
    }
    var unit: String { milliseconds > 0 && minutes == 0 ? "秒" : "分钟" }
    var display: String { "\(amount) \(unit)" }
}

private struct ReadingSample {
    let date: Date
    let uptime: TimeInterval
    let atEnd: Bool

    // A five-second heartbeat normally bounds each delta. Don't count a wall
    // clock correction, a missed suspension or the time a process was frozen.
    func slices(until end: ReadingSample, calendar: Calendar = ReadingPeriod.calendar) -> [(day: Int, ms: Int)] {
        let elapsed = end.uptime - uptime
        let wall = end.date.timeIntervalSince(date)
        guard elapsed > 0, elapsed <= 15, wall > 0, abs(elapsed - wall) < 1 else { return [] }
        let total = Int((elapsed * 1000).rounded())
        guard total > 0 else { return [] }
        let day = ReadingPeriod.key(date, calendar)
        if let midnight = calendar.dateInterval(of: .day, for: date)?.end, midnight < end.date {
            let first = min(total, Int((Double(total) * midnight.timeIntervalSince(date) / wall).rounded()))
            return [(day, first), (ReadingPeriod.key(end.date, calendar), total - first)].filter { $0.1 > 0 }
        }
        return [(day, total)]
    }

    // A single continuous second earns completion only on the civil day it ends.
    func completionDay(since start: TimeInterval, until end: ReadingSample, calendar: Calendar) -> Int? {
        let threshold = start + 1
        guard atEnd, uptime < threshold, threshold <= end.uptime else { return nil }
        let fraction = (threshold - uptime) / (end.uptime - uptime)
        return ReadingPeriod.key(date.addingTimeInterval(end.date.timeIntervalSince(date) * fraction), calendar)
    }
}

struct ReadingTotals {
    var milliseconds = 0
    var active = 0
    var finished = 0
    var visits = 0
    var notes = 0
    var dayCount = 0
    var firstDay = 0

    var seconds: Int { milliseconds / 1000 }
    var minutes: Int { seconds / 60 }
    var clock: String { String(format: "%d:%02d", minutes, seconds % 60) }
}

struct BookReadingSummary {
    var duration = 0, days = 0, first = 0, latest = 0, bestDay = 0, bestDuration = 0, notes = 0
    var state = 0, favorite = false, rating = 0
}

struct BookReadingBucket: Identifiable {
    let id: Int
    let milliseconds: Int
}

struct ReadingRank: Identifiable {
    let id: String
    let entryID: String?
    let milliseconds: Int
}

struct ReadingInterval: Identifiable {
    let id: String
    // Empty for historical visits for which no local clock was recorded.
    let start: String
    let end: String
    let milliseconds: Int
}

enum ReadingGoal {
    static let durationKey = "mangareader.statistics.dailyMinutes"
    static let reminderKey = "mangareader.statistics.remind"
    static let pendingDayKey = "mangareader.statistics.pendingDay"
    static let reminderDayKey = "mangareader.statistics.remindedDay"

    static func reached(enabled: Bool, minutes: Int, day: Int, lastDay: Int, total: Int, added: Int) -> Bool {
        guard enabled, (1...240).contains(minutes), day != lastDay else { return false }
        let goal = minutes * 60_000
        return total >= goal && total - added < goal
    }
}

private enum StatisticsFailure: LocalizedError {
    case database
    var errorDescription: String? { "无法读取或保存阅读统计，请检查设备存储空间后重试。" }
}

// One tiny row per open chapter per day. A background/foreground transition,
// settings sheet or periodic checkpoint never starts a second visit.
@MainActor
final class ReadingStatisticsStore {
    static let shared = ReadingStatisticsStore()
    private var connection: OpaquePointer?
    private let path: String?
    fileprivate init(path: String? = nil) { self.path = path }
    deinit { if let connection { sqlite3_close_v2(connection) } }

    private func database() throws -> OpaquePointer {
        if let connection { return connection }
        let location: String
        if let path { location = path }
        else {
            let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
            location = directory.appendingPathComponent("ReadingStatistics.sqlite").path
        }
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(location, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw StatisticsFailure.database
        }
        sqlite3_busy_timeout(db, 250)
        let schema = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS visits(
          day INTEGER NOT NULL, visit TEXT NOT NULL, book TEXT NOT NULL,
          ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, PRIMARY KEY(day,visit,book)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS note_counts(
          book TEXT NOT NULL, day INTEGER NOT NULL, amount INTEGER NOT NULL,
          PRIMARY KEY(book,day)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS notes_by_day ON note_counts(day);
        CREATE TABLE IF NOT EXISTS visit_times(
          day INTEGER NOT NULL, visit TEXT NOT NULL, started TEXT NOT NULL, ended TEXT NOT NULL,
          PRIMARY KEY(day,visit)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS book_links(
          book TEXT PRIMARY KEY, entry_id TEXT NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS visits_by_book ON visits(book);
        CREATE TABLE IF NOT EXISTS book_choices(
          book TEXT PRIMARY KEY, state INTEGER, favorite INTEGER NOT NULL DEFAULT 0,
          rating INTEGER NOT NULL DEFAULT 0
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS favorite_books ON book_choices(favorite,book);
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close_v2(db)
            throw StatisticsFailure.database
        }
        connection = db
        return db
    }

    private enum Value { case number(Int), text(String) }

    private func withStatement<T>(_ sql: String, _ values: [Value], _ action: (OpaquePointer) throws -> T) throws -> T {
        let db = try database()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw StatisticsFailure.database
        }
        defer { sqlite3_finalize(statement) }
        for (i, value) in values.enumerated() {
            let position = Int32(i + 1)
            let result: Int32
            switch value {
            case .number(let value): result = sqlite3_bind_int64(statement, position, Int64(value))
            case .text(let text):
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                result = sqlite3_bind_text(statement, position, text, -1, transient)
            }
            guard result == SQLITE_OK else { throw StatisticsFailure.database }
        }
        return try action(statement)
    }

    @discardableResult private func run(_ sql: String, _ values: [Value] = [], columns: Int = 0) throws -> [Int] {
        try withStatement(sql, values) { statement in
            guard sqlite3_step(statement) == (columns == 0 ? SQLITE_DONE : SQLITE_ROW) else { throw StatisticsFailure.database }
            return (0..<columns).map { Int(sqlite3_column_int64(statement, Int32($0))) }
        }
    }

    private func rows<T>(_ sql: String, _ values: [Value], read: (OpaquePointer) -> T) throws -> [T] {
        try withStatement(sql, values) { statement in
            var result: [T] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW: result.append(read(statement))
                case SQLITE_DONE: return result
                default: throw StatisticsFailure.database
                }
            }
        }
    }

    private func text(_ row: OpaquePointer, _ column: Int32) -> String? {
        guard let chars = sqlite3_column_text(row, column) else { return nil }
        return String(cString: chars)
    }

    private func transaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do { try body(); try run("COMMIT") }
        catch { _ = try? run("ROLLBACK"); throw error }
    }

    // A pause drops the reader's previous sample. Only join intervals sharing
    // an exact endpoint, even when a pause does not change the visit UUID.
    private var endRuns: [String: (book: String, start: TimeInterval, last: ReadingSample)] = [:]

    private func clock(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }

    fileprivate func record(book: String, visit: String, previous: ReadingSample, now: ReadingSample,
                            calendar: Calendar = ReadingPeriod.calendar, entryID: String? = nil) throws -> Int {
        endRuns = endRuns.filter { now.uptime - $0.value.last.uptime <= 15 }
        let prior = endRuns.removeValue(forKey: visit)
        var slices = previous.slices(until: now, calendar: calendar)
        guard !slices.isEmpty else { return 0 }
        let contiguous = prior?.book == book && prior?.last.uptime == previous.uptime && prior?.last.date == previous.date
        let start = contiguous ? (prior?.start ?? previous.uptime) : previous.uptime
        let finished = previous.completionDay(since: start, until: now, calendar: calendar)
        if let finished, !slices.contains(where: { $0.day == finished }) {
            // Exactly midnight may have no elapsed milliseconds in the new day.
            slices.append((finished, 0))
        }
        let firstDay = ReadingPeriod.key(previous.date, calendar)
        let lastDay = ReadingPeriod.key(now.date, calendar)
        try transaction {
            for (day, ms) in slices {
                // Keep old completions. Short, separate visits to the final page never add up.
                try run("""
                INSERT INTO visits(day, visit, book, ms, end_ms) VALUES(?, ?, ?, ?, ?)
                ON CONFLICT(day, visit, book) DO UPDATE SET
                  ms = ms + excluded.ms, end_ms = MAX(end_ms, excluded.end_ms)
                """, [.number(day), .text(visit), .text(book), .number(ms), .number(day == finished ? 1000 : 0)])
                guard ms > 0 else { continue }
                let from = day == firstDay ? previous.date : calendar.startOfDay(for: now.date)
                let until = day == lastDay ? clock(now.date, calendar) : "24:00:00"
                try run("""
                INSERT INTO visit_times(day, visit, started, ended) VALUES(?, ?, ?, ?)
                ON CONFLICT(day, visit) DO UPDATE SET ended = excluded.ended
                """, [.number(day), .text(visit), .text(clock(from, calendar)), .text(until)])
            }
            if let entryID, UUID(uuidString: entryID) != nil {
                try run("""
                INSERT INTO book_links(book, entry_id) VALUES(?, ?)
                ON CONFLICT(book) DO UPDATE SET entry_id = excluded.entry_id WHERE entry_id <> excluded.entry_id
                """, [.text(book), .text(entryID)])
            }
        }
        if previous.atEnd && now.atEnd { endRuns[visit] = (book, start, now) }
        return slices.first { $0.day == lastDay }?.ms ?? 0
    }

    fileprivate func replaceNotes(book: String, counts: [Int: Int]) throws {
        try transaction {
            try run("DELETE FROM note_counts WHERE book = ?", [.text(book)])
            for (day, count) in counts where count > 0 {
                try run("INSERT INTO note_counts(book, day, amount) VALUES(?, ?, ?)",
                        [.text(book), .number(day), .number(count)])
            }
        }
    }

    // Manual state does not overwrite a visit or reset the saved reading position.
    func choose(book: String, entryID: String?, state: Int? = nil,
                favorite: Bool? = nil, rating: Int? = nil) throws {
        try transaction {
            if let entryID {
                try run("INSERT OR REPLACE INTO book_links(book,entry_id) VALUES(?,?)",
                        [.text(book), .text(entryID)])
            }
            try run("INSERT OR IGNORE INTO book_choices(book) VALUES(?)", [.text(book)])
            if let state {
                try run("UPDATE book_choices SET state = ? WHERE book = ?",
                        [.number(min(2, max(0, state))), .text(book)])
            }
            if let favorite {
                try run("UPDATE book_choices SET favorite = ? WHERE book = ?",
                        [.number(favorite ? 1 : 0), .text(book)])
            }
            if let rating {
                try run("UPDATE book_choices SET rating = ? WHERE book = ?",
                        [.number(min(5, max(0, rating))), .text(book)])
            }
        }
    }

    func bookSummary(_ book: String) throws -> BookReadingSummary {
        let data = try run("""
        WITH daily AS (
          SELECT day, SUM(ms) AS duration, MAX(end_ms) AS finished
          FROM visits WHERE book=?1 AND ms>0 GROUP BY day
        ), best AS (SELECT day,duration FROM daily ORDER BY duration DESC,day DESC LIMIT 1)
        SELECT SUM(duration), COUNT(*), MIN(day), MAX(day), (SELECT day FROM best),
          (SELECT duration FROM best), (SELECT SUM(amount) FROM note_counts WHERE book=?1),
          COALESCE((SELECT state FROM book_choices WHERE book=?1),
            CASE WHEN MAX(finished)>=1000 THEN 2 WHEN COUNT(*)>0 THEN 1 ELSE 0 END),
          (SELECT favorite FROM book_choices WHERE book=?1), (SELECT rating FROM book_choices WHERE book=?1)
        FROM daily
        """, [.text(book)], columns: 10)
        return BookReadingSummary(duration: data[0], days: data[1], first: data[2], latest: data[3],
                                  bestDay: data[4], bestDuration: data[5], notes: data[6],
                                  state: data[7], favorite: data[8] != 0, rating: data[9])
    }

    func bookPeriods(_ book: String, month: Int? = nil, before: Int = Int.max,
                     limit: Int = 12) throws -> (items: [BookReadingBucket], more: Bool) {
        let size = min(31, max(1, limit))
        let key = min(999912, max(0, month ?? 0))
        var items = try rows("""
        SELECT day / ?2 AS bucket, SUM(ms) FROM visits
        WHERE book=?1 AND ms>0 AND day>=?3 AND day<?4
        GROUP BY bucket HAVING bucket < ?5 ORDER BY bucket DESC LIMIT ?6
        """, [.text(book), .number(month == nil ? 100 : 1), .number(key * 100),
              .number(month == nil ? Int.max : key * 100 + 32), .number(before), .number(size+1)]) { row in
            BookReadingBucket(id: Int(sqlite3_column_int64(row,0)), milliseconds: Int(sqlite3_column_int64(row,1)))
        }
        let more = items.count > size
        if more { items.removeLast() }
        return (items, more)
    }

    func favorites(after: String = "", limit: Int = 24) throws -> (items: [ReadingRank], more: Bool) {
        let size = min(48, max(1, limit))
        var items = try rows("""
        SELECT c.book,l.entry_id,(SELECT SUM(ms) FROM visits WHERE book=c.book)
        FROM book_choices c LEFT JOIN book_links l ON l.book=c.book
        WHERE c.favorite=1 AND c.book>?1 ORDER BY c.book LIMIT ?2
        """, [.text(after), .number(size+1)]) { row in
            ReadingRank(id: text(row,0) ?? "", entryID: text(row,1), milliseconds: Int(sqlite3_column_int64(row,2)))
        }
        let more = items.count > size
        if more { items.removeLast() }
        return (items, more)
    }

    func totals(_ days: Range<Int>) throws -> ReadingTotals {
        let row = try run("""
        SELECT COALESCE(SUM(ms), 0), COUNT(DISTINCT CASE WHEN COALESCE(c.state,1)>0 THEN v.book END),
               COUNT(DISTINCT CASE WHEN c.state=2 OR (c.state IS NULL AND end_ms>=1000) THEN v.book END),
               COUNT(DISTINCT visit),
               (SELECT COALESCE(SUM(amount), 0) FROM note_counts WHERE day >= ?1 AND day < ?2),
               COUNT(DISTINCT CASE WHEN ms > 0 THEN day END),
               COALESCE(MIN(CASE WHEN ms > 0 THEN day END), 0)
        FROM visits v LEFT JOIN book_choices c ON c.book=v.book WHERE day >= ?1 AND day < ?2
        """, [.number(days.lowerBound), .number(days.upperBound)], columns: 7)
        return ReadingTotals(milliseconds: row[0], active: row[1] - row[2], finished: row[2], visits: row[3],
                             notes: row[4], dayCount: row[5], firstDay: row[6])
    }

    func needsLinks() throws -> Bool {
        try run("""
        SELECT EXISTS(SELECT 1 FROM visits v WHERE v.ms > 0
          AND NOT EXISTS(SELECT 1 FROM book_links l WHERE l.book = v.book))
        """, columns: 1)[0] != 0
    }

    // Backfill only hashes already in the log. Do not overwrite a newer reading.
    func link(book: String, entryID: String) throws {
        guard UUID(uuidString: entryID) != nil else { return }
        try run("""
        INSERT OR IGNORE INTO book_links(book, entry_id)
        SELECT ?1, ?2 WHERE EXISTS (SELECT 1 FROM visits WHERE book = ?1 AND ms > 0)
        """, [.text(book), .text(entryID)])
    }

    // Gregorian civil keys, not elapsed seconds. Page by the next complete
    // bucket, so a page boundary never truncates a month's or year's duration.
    func buckets(_ days: Range<Int>, divisor: Int) throws -> [Int: Int] {
        guard [1, 100, 10_000].contains(divisor) else { throw StatisticsFailure.database }
        var lower = max(days.lowerBound, 10101)
        let upper = min(days.upperBound, 100_000_101)
        guard lower < upper else { return [:] }
        guard divisor != 1 || upper - lower <= 10_000 else { throw StatisticsFailure.database }
        var result: [Int: Int] = [:]
        while lower < upper {
            let values = try rows("""
            SELECT day / ?3 AS bucket, SUM(ms) FROM visits
            WHERE day >= ?1 AND day < ?2 AND ms > 0
            GROUP BY bucket ORDER BY bucket LIMIT 128
            """, [.number(lower), .number(upper), .number(divisor)]) { row in
                (Int(sqlite3_column_int64(row, 0)), Int(sqlite3_column_int64(row, 1)))
            }
            for (key, ms) in values { result[key] = ms }
            guard values.count == 128, let last = values.last else { break }
            lower = (last.0 + 1) * divisor
        }
        return result
    }

    func ranking(_ days: Range<Int>, after: ReadingRank? = nil, limit: Int = 5) throws -> (items: [ReadingRank], more: Bool) {
        let size = min(36, max(1, limit))
        var items = try rows("""
        SELECT v.book, l.entry_id, SUM(v.ms) AS duration
        FROM visits v LEFT JOIN book_links l ON l.book = v.book
        WHERE v.day >= ?1 AND v.day < ?2 AND v.ms > 0
        GROUP BY v.book
        HAVING ?3 = 0 OR duration < ?4 OR (duration = ?4 AND v.book > ?5)
        ORDER BY duration DESC, v.book ASC LIMIT ?6
        """, [.number(days.lowerBound), .number(days.upperBound), .number(after == nil ? 0 : 1),
              .number(after?.milliseconds ?? 0), .text(after?.id ?? ""), .number(size + 1)]) { row in
            ReadingRank(id: text(row, 0) ?? "", entryID: text(row, 1), milliseconds: Int(sqlite3_column_int64(row, 2)))
        }
        let more = items.count > size
        if more { items.removeLast() }
        return (items, more)
    }

    func intervals(day: Int, after: ReadingInterval? = nil, limit: Int = 10) throws -> (items: [ReadingInterval], more: Bool) {
        let size = min(36, max(1, limit))
        var items = try rows("""
        SELECT v.visit, COALESCE(t.started,''), COALESCE(t.ended,''), SUM(v.ms)
        FROM visits v LEFT JOIN visit_times t ON t.day = v.day AND t.visit = v.visit
        WHERE v.day = ?1 AND v.ms > 0 AND (?2 = 0 OR COALESCE(t.started,'') < ?3
          OR (COALESCE(t.started,'') = ?3 AND v.visit > ?4))
        GROUP BY v.visit ORDER BY 2 DESC, v.visit ASC LIMIT ?5
        """, [.number(day), .number(after == nil ? 0 : 1), .text(after?.start ?? ""),
              .text(after?.id ?? ""), .number(size + 1)]) { row in
            ReadingInterval(id: text(row, 0) ?? "", start: text(row, 1) ?? "", end: text(row, 2) ?? "",
                            milliseconds: Int(sqlite3_column_int64(row, 3)))
        }
        let more = items.count > size
        if more { items.removeLast() }
        return (items, more)
    }

    // nil means all books in the selected period. An empty selection never means all.
    func removeVisits(_ days: Range<Int>, books: Set<String>?) throws {
        guard !days.isEmpty, books?.isEmpty != true else { return }
        let bounds: [Value] = [.number(days.lowerBound), .number(days.upperBound)]
        try transaction {
            let base = "DELETE FROM visits WHERE day >= ? AND day < ?"
            if let books {
                var remaining = books[...]
                while !remaining.isEmpty {
                    let batch = remaining.prefix(36)
                    let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                    try run(base + " AND book IN (" + placeholders + ")", bounds + batch.map(Value.text))
                    remaining = remaining.dropFirst(batch.count)
                }
            } else {
                try run(base, bounds)
            }
            try run("""
            DELETE FROM visit_times WHERE day >= ? AND day < ?
              AND NOT EXISTS(SELECT 1 FROM visits v WHERE v.day = visit_times.day AND v.visit = visit_times.visit)
            """, bounds)
        }
    }

    fileprivate func duration(day: Int) throws -> Int {
        try run("SELECT COALESCE(SUM(ms),0) FROM visits WHERE day = ?", [.number(day)], columns: 1)[0]
    }
}

#if STATISTICS_CHECK
private extension ReadingStatisticsStore {
    func seedPriorVisit() throws {
        try run("INSERT INTO visits VALUES (20270101, 'legacy', 'old', 12500, 1500)")
        try replaceNotes(book: "old", counts: [20270101: 2])
    }
}

@main
private enum StatisticsCheck {
    @MainActor static func main() throws {
        var calendar = ReadingPeriod.calendar
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let midnight = calendar.date(from: DateComponents(year: 2027, month: 1, day: 1))!
        let anchor = calendar.date(from: DateComponents(year: 2026, month: 12, day: 12))!
        for period in [ReadingPeriod.week, .month, .year] {
            let previous = period.shifted(anchor, by: -1, today: anchor, calendar: calendar)!
            precondition(period.shifted(previous, by: 1, today: anchor, calendar: calendar) == nil)
        }
        let leap = calendar.date(from: DateComponents(year: 2024, month: 2, day: 2))!
        let leapPoints = ReadingPeriod.month.points(leap, values: [20240229: 100], calendar: calendar)
        precondition(leapPoints.count == 29 && leapPoints.last?.milliseconds == 100)
        let weekPoints = ReadingPeriod.week.points(midnight, values: [20270101: 100], calendar: calendar)
        precondition(weekPoints[0].key == 20261228 && weekPoints[4].milliseconds == 100)
        precondition(ReadingTotals(milliseconds: 45_000).display == "45 秒")
        precondition(ReadingTotals(milliseconds: 60_000).display == "1 分钟")
        let yesterday = midnight.addingTimeInterval(-1)
        let store = ReadingStatisticsStore(path: ":memory:")
        let all = ReadingPeriod.all.days(midnight, in: calendar)
        let first = ReadingSample(date: yesterday, uptime: 5, atEnd: false)
        let next = ReadingSample(date: midnight.addingTimeInterval(2), uptime: 8, atEnd: true)
        let last = ReadingSample(date: midnight.addingTimeInterval(4), uptime: 10, atEnd: true)
        let after = try store.record(book: "A", visit: "one", previous: first, now: next, calendar: calendar)
        precondition(after == 2000)
        _ = try store.record(book: "A", visit: "one", previous: next, now: last, calendar: calendar)
        _ = try store.record(book: "A", visit: "two", previous: next, now: last, calendar: calendar)
        _ = try store.record(book: "B", visit: "three", previous: first, now: next, calendar: calendar)
        let frozen = ReadingSample(date: midnight.addingTimeInterval(500), uptime: 506, atEnd: true)
        let drift = ReadingSample(date: midnight.addingTimeInterval(500), uptime: 11, atEnd: true)
        precondition(last.slices(until: frozen).isEmpty && last.slices(until: drift).isEmpty && last.slices(until: first).isEmpty)
        let old = try store.totals(ReadingPeriod.year.days(yesterday, in: calendar))
        let today = try store.totals(ReadingPeriod.day.days(midnight, in: calendar))
        let week = try store.totals(ReadingPeriod.week.days(midnight, in: calendar))
        let month = try store.totals(ReadingPeriod.month.days(midnight, in: calendar))
        precondition(old.milliseconds == 2000 && old.finished == 0 && old.active == 2)
        precondition(today.milliseconds == 8000 && today.active == 1 && today.finished == 1 && today.visits == 3)
        precondition(month.milliseconds == 8000 && week.milliseconds == 10000 && week.visits == 3)
        try store.replaceNotes(book: "A", counts: [20261231: 1, 20270101: 2])
        try store.replaceNotes(book: "A", counts: [20261231: 1, 20270101: 1])
        let summary = try store.totals(all)
        precondition(summary.notes == 2 && summary.milliseconds == 10000 && summary.visits == 3)
        try store.replaceNotes(book: "A", counts: [:])
        let deleted = try store.totals(all)
        precondition(deleted.notes == 0 && deleted.milliseconds == summary.milliseconds)
        let daily = try store.duration(day: 20270101)
        precondition(daily == 8000)
        precondition(ReadingGoal.reached(enabled: true, minutes: 1, day: 2, lastDay: 1, total: 60001, added: 10))
        precondition(!ReadingGoal.reached(enabled: true, minutes: 1, day: 2, lastDay: 2, total: 60001, added: 10))
        precondition(!ReadingGoal.reached(enabled: false, minutes: 1, day: 2, lastDay: 1, total: 60001, added: 10))
        precondition(!ReadingGoal.reached(enabled: true, minutes: 0, day: 2, lastDay: 1, total: 60001, added: 10))
        let endings = ReadingStatisticsStore(path: ":memory:")
        func sample(_ offset: Double, _ atEnd: Bool = true) -> ReadingSample {
            ReadingSample(date: midnight.addingTimeInterval(offset), uptime: 100 + offset, atEnd: atEnd)
        }
        @MainActor func interval(_ id: String, _ a: ReadingSample, _ b: ReadingSample) throws {
            _ = try endings.record(book: id, visit: id, previous: a, now: b, calendar: calendar)
        }
        try interval("cross", sample(-0.6), sample(0.6))
        try interval("exact", sample(-1), sample(0))
        try interval("earlier", sample(-2), sample(3))
        try interval("earlier", sample(3), sample(5))
        let detail = try endings.bookSummary("earlier")
        precondition(detail.duration == 7000 && detail.days == 2 && detail.bestDuration == 5000)
        let recent = try endings.bookPeriods("earlier", limit: 1)
        let prior = try endings.bookPeriods("earlier", before: recent.items[0].id, limit: 1)
        let dates = try endings.bookPeriods("earlier", month: 202701, limit: 31)
        precondition(recent.more && !prior.more && prior.items[0].id == 202612 && dates.items[0].id == 20270101)
        let choices = ReadingStatisticsStore(path: ":memory:")
        try choices.choose(book: "title", entryID: "id", state: 2, favorite: true, rating: 5)
        let fav = try choices.favorites()
        let selectedBook = try choices.bookSummary("title")
        precondition(fav.items.first?.entryID == "id" && selectedBook.rating == 5 && selectedBook.state == 2)
        try choices.choose(book: "title", entryID: nil, favorite: false)
        let clearedFav = try choices.favorites()
        precondition(clearedFav.items.isEmpty)
        print("PASS: book summary, best day, month cursor, day drilldown, rating and favorites")
        let before = try endings.totals(ReadingPeriod.day.days(yesterday, in: calendar))
        let afterMidnight = try endings.totals(ReadingPeriod.day.days(midnight, in: calendar))
        precondition(before.finished == 1 && before.milliseconds == 3600)
        precondition(afterMidnight.finished == 2 && afterMidnight.milliseconds == 5600)
        try interval("pause", sample(5), sample(5.6))
        try interval("pause", sample(6), sample(6.6))
        try interval("leave", sample(7), sample(7.6, false))
        try interval("leave", sample(7.6, false), sample(8))
        try interval("leave", sample(8), sample(8.6))
        let separate = try endings.totals(all)
        precondition(separate.finished == 3 && separate.active == 2)
        try interval("pause", sample(6.6), sample(7))
        let continuous = try endings.totals(all)
        precondition(continuous.finished == 4 && continuous.active == 1 && continuous.visits == 5)
        precondition(summary.dayCount == 2 && summary.firstDay == 20261231)
        let oldTimes = try store.intervals(day: 20261231)
        let todayTimes = try store.intervals(day: 20270101)
        precondition(oldTimes.items.first?.start == "23:59:59" && oldTimes.items.first?.end == "24:00:00")
        let overnight = todayTimes.items.first { $0.id == "one" }
        precondition(overnight?.start == "00:00:00" && overnight?.end == "00:00:04" && overnight?.milliseconds == 4000)
        let exact = ReadingStatisticsStore(path: ":memory:")
        _ = try exact.record(book: "end", visit: "end", previous: sample(-1), now: sample(0), calendar: calendar)
        let eventOnly = try exact.totals(ReadingPeriod.day.days(midnight, in: calendar))
        precondition(eventOnly.finished == 1 && eventOnly.dayCount == 0 && eventOnly.firstDay == 0)
        let monthBins = try store.buckets(all, divisor: 100)
        let yearBins = try store.buckets(all, divisor: 10000)
        precondition(monthBins == [202612: 2000, 202701: 8000] && yearBins == [2026: 2000, 2027: 8000])
        do { _ = try store.buckets(all, divisor: 1); preconditionFailure() }
        catch StatisticsFailure.database { }
        do { _ = try store.buckets(all, divisor: 0); preconditionFailure() }
        catch StatisticsFailure.database { }

        let reports = ReadingStatisticsStore(path: ":memory:")
        try reports.seedPriorVisit()
        let pending = try reports.needsLinks()
        let oldVisit = try reports.intervals(day: 20270101).items.first
        precondition(pending && oldVisit?.start == "" && oldVisit?.end == "" && oldVisit?.milliseconds == 12500)
        let uuid = UUID().uuidString
        try reports.link(book: "old", entryID: uuid)
        let linked = try reports.ranking(all)
        let remaining = try reports.needsLinks()
        precondition(!remaining && linked.items.first?.id == "old" && linked.items.first?.entryID == uuid)
        for i in 0..<39 {
            let id = String(format: "entry-%02d", i)
            _ = try reports.record(book: id, visit: id, previous: sample(5, false), now: sample(6, false),
                                   calendar: calendar, entryID: UUID().uuidString)
        }
        let rank1 = try reports.ranking(all, limit: 100)
        let rank2 = try reports.ranking(all, after: rank1.items.last)
        let time1 = try reports.intervals(day: 20270101, limit: 36)
        let time2 = try reports.intervals(day: 20270101, after: time1.items.last)
        precondition(rank1.more && !rank2.more && rank2.items.count == 4 && rank2.items.last?.id == "entry-38")
        precondition(time1.more && !time2.more && time2.items.count == 4 && time2.items.last?.id == "legacy")
        precondition(Set((rank1.items + rank2.items).map { $0.id }).count == 40)
        precondition(Set((time1.items + time2.items).map { $0.id }).count == 40)
        let report = try reports.totals(all)
        precondition(report.milliseconds == 51500 && report.notes == 2 && report.finished == 1 && report.dayCount == 1)
        for n in 1...130 {
            let start = calendar.date(byAdding: .day, value: n, to: midnight)!
            let a = ReadingSample(date: start, uptime: 1, atEnd: false)
            let b = ReadingSample(date: start.addingTimeInterval(1), uptime: 2, atEnd: false)
            _ = try reports.record(book: "old", visit: "day-\(n)", previous: a, now: b, calendar: calendar)
        }
        let days = try reports.buckets(20270101..<20280101, divisor: 1)
        precondition(days.count == 131 && days.values.reduce(0, +) == 181500)
        let newYear = 20270101..<20270102
        try reports.removeVisits(newYear, books: [])
        let untouched = try reports.totals(newYear)
        precondition(untouched.visits == 40)
        let selected = Set((rank1.items + rank2.items).map { $0.id }).subtracting(["old"])
        try reports.removeVisits(newYear, books: selected)
        let kept = try reports.totals(newYear)
        precondition(kept.visits == 1 && kept.milliseconds == 12500 && kept.notes == 2)
        try reports.removeVisits(newYear, books: nil)
        let cleared = try reports.totals(newYear)
        let outside = try reports.totals(all)
        let links = try reports.ranking(all)
        precondition(cleared.visits == 0 && cleared.notes == 2 && cleared.firstDay == 0)
        precondition(outside.dayCount == 130 && outside.milliseconds == 130000 && links.items.first?.entryID == uuid)
        try store.removeVisits(newYear, books: ["A"])
        let previousDay = try store.totals(20261231..<20270101)
        let currentDay = try store.intervals(day: 20270101)
        precondition(previousDay.visits == 2 && currentDay.items.count == 1 && currentDay.items.first?.id == "three")
        print("PASS: civil days, midnight, continuous completion, notes, daily reminders, prior visits, links, buckets, paged ranking and intervals, scoped deletion")
    }
}
#endif

#if os(iOS) && !STATISTICS_CHECK
struct ReadingSubject {
    let id: String
    let statisticsKey: String

    init(id: String, key: String) {
        self.id = id
        self.statisticsKey = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
    }
}

extension ChapterReference {
    var subject: ReadingSubject {
        // Preserve the hash used by earlier builds and by offline copies.
        ReadingSubject(id: id, key: remoteKey.isEmpty ? id : remoteKey)
    }
}

extension ReadingStatisticsStore {
    // Older builds kept only a one-way hash. Resolve it locally without persisting
    // filenames, paths or WebDAV URLs. Process at most one catalog page per turn.
    func resolveOldLinks(in library: LibraryStore) async throws -> Bool {
        guard try needsLinks() else { return false }
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            let page = try library.statisticsEntries(after: cursor)
            for entry in page.items {
                try link(book: library.reference(entry).subject.statisticsKey, entryID: entry.id)
            }
            cursor = page.next
            await Task.yield()
        } while cursor != nil
        return true
    }

    func syncNotes(chapter: ChapterReference, bookmarks: [ReaderBookmark]) throws {
        try syncNotes(subject: chapter.subject, bookmarks: bookmarks)
    }

    func syncNotes(subject: ReadingSubject, bookmarks: [ReaderBookmark]) throws {
        var counts: [Int: Int] = [:]
        for mark in bookmarks where mark.note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            counts[ReadingPeriod.key(mark.noteCreatedAt ?? mark.date), default: 0] += 1
        }
        try replaceNotes(book: subject.statisticsKey, counts: counts)
    }
}

extension View {
    func readingStatistics(chapter: ChapterReference, enabled: Bool, atEnd: Bool) -> some View {
        readingStatistics(chapter: chapter.subject, enabled: enabled, atEnd: atEnd)
    }

    func readingStatistics(chapter: ReadingSubject, enabled: Bool, atEnd: Bool) -> some View {
        modifier(ReadingClock(chapter: chapter, enabled: enabled, atEnd: atEnd))
    }
}

private struct ReadingClock: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Environment(LibraryStore.self) private var library
    let chapter: ReadingSubject
    let enabled: Bool
    let atEnd: Bool
    @State private var sample: ReadingSample?
    @State private var sampleOwner: ReadingSubject?
    @State private var visit = UUID().uuidString
    @State private var congratulating = false
    @State private var reportedError = false
    @AppStorage(ReadingGoal.durationKey) private var minutes = 0
    @AppStorage(ReadingGoal.reminderKey) private var reminders = false
    @AppStorage(ReadingGoal.pendingDayKey) private var pendingDay = 0
    @AppStorage(ReadingGoal.reminderDayKey) private var remindedDay = 0
    private var active: Bool { enabled && phase == .active && !congratulating }

    func body(content: Content) -> some View {
        content
            .onAppear { checkpoint(continuing: active) }
            .onChange(of: active) { _, active in checkpoint(continuing: active) }
            .onChange(of: chapter.id) { _, _ in checkpoint(continuing: active) }
            .onChange(of: atEnd) { _, _ in checkpoint(continuing: active) }
            .onDisappear { checkpoint(continuing: false) }
            .task(id: active ? chapter.id + (atEnd ? ":end" : ":reading") : nil) {
                guard active else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard !Task.isCancelled, sample != nil else { return }
                    checkpoint(continuing: true)
                }
            }
            .alert("已达成今日阅读目标", isPresented: $congratulating) {
                Button("继续阅读", role: .cancel) {}
            } message: { Text("今天已阅读 \(minutes) 分钟。") }
    }

    private func checkpoint(continuing: Bool) {
        let now = ReadingSample(date: Date(), uptime: ProcessInfo.processInfo.systemUptime, atEnd: atEnd)
        let previous = sample
        let owner = sampleOwner ?? chapter
        let priorVisit = visit
        if owner.id != chapter.id { visit = UUID().uuidString }
        sampleOwner = chapter
        sample = continuing ? now : nil
        do {
            let store = ReadingStatisticsStore.shared
            let day = ReadingPeriod.key(now.date)
            if let previous {
                let added = try store.record(book: owner.statisticsKey, visit: priorVisit, previous: previous, now: now, entryID: owner.id)
                if added > 0, reminders, minutes > 0, remindedDay != day {
                    let total = try store.duration(day: day)
                    if ReadingGoal.reached(enabled: reminders, minutes: minutes, day: day, lastDay: remindedDay,
                                           total: total, added: added) {
                        // Crossing the target while closing a sheet or resigning
                        // active must wait for the next foreground presentation.
                        pendingDay = day
                    }
                }
            }
            if continuing, reminders, minutes > 0, pendingDay == day, remindedDay != day {
                pendingDay = 0
                remindedDay = day
                congratulating = true
                sample = nil
            }
        } catch {
            if !reportedError { reportedError = true; library.failure = error.localizedDescription }
        }
    }
}
#endif
