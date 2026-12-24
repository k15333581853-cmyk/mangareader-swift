import Foundation
import Observation
import SQLite3

private enum Value { case text(String), number(Int), real(Double) }

private func text(_ row: OpaquePointer, _ i: Int32) -> String {
    guard let bytes = sqlite3_column_text(row, i) else { return "" }
    return String(cString: bytes)
}

/// Each connection belongs to one executor. In particular, background removal
/// never runs a transaction on the UI's connection.
private final class AudioDatabase {
    let handle: OpaquePointer
    let root: URL
    deinit { sqlite3_close_v2(handle) }

    init(root directory: URL, initialize: Bool = false) throws {
        root = directory
        if initialize { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        let path = directory.appendingPathComponent("Catalog.sqlite").path
        var raw: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | (initialize ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(path, &raw, flags, nil) == SQLITE_OK,
              let db = raw else {
            if let raw { sqlite3_close_v2(raw) }
            throw ComicError.remote("无法打开音频资料库。")
        }
        handle = db
        sqlite3_busy_timeout(db, 250)
        // SQLite enables foreign keys separately on each connection, including
        // the worker that deletes all tracks from an album.
        guard sqlite3_exec(db, "PRAGMA foreign_keys=ON", nil, nil, nil) == SQLITE_OK else {
            throw ComicError.remote("无法启用音频列表关联。")
        }
        guard initialize else { return }
        let schema = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS tracks(
            id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, digest TEXT NOT NULL, ext TEXT NOT NULL,
            album TEXT NOT NULL, album_order TEXT NOT NULL, title TEXT NOT NULL, title_order TEXT NOT NULL,
            artist TEXT NOT NULL, search TEXT NOT NULL, duration REAL NOT NULL, position REAL NOT NULL DEFAULT 0,
            played INTEGER NOT NULL DEFAULT 0, UNIQUE(kind, digest)
        );
        CREATE INDEX IF NOT EXISTS audio_queue ON tracks(kind, album, title_order, id);
        CREATE INDEX IF NOT EXISTS audio_albums ON tracks(kind, album_order, album);
        CREATE INDEX IF NOT EXISTS audio_library_order ON tracks(kind, album_order, album, title_order, id);
        CREATE INDEX IF NOT EXISTS audio_recents ON tracks(kind, played DESC, id);
        CREATE TABLE IF NOT EXISTS audio_cleanup(
            id TEXT PRIMARY KEY NOT NULL, ext TEXT NOT NULL, batch TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS audio_cleanup_batch ON audio_cleanup(batch, id);
        CREATE TABLE IF NOT EXISTS audio_playlists(
            id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL COLLATE NOCASE,
            name_order TEXT NOT NULL, UNIQUE(kind, name)
        );
        CREATE INDEX IF NOT EXISTS audio_playlists_order ON audio_playlists(kind, name_order, id);
        CREATE TABLE IF NOT EXISTS audio_members(
            list_id TEXT NOT NULL REFERENCES audio_playlists(id) ON DELETE CASCADE,
            track_id TEXT NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
            ordinal INTEGER NOT NULL, PRIMARY KEY(list_id, track_id)
        );
        CREATE INDEX IF NOT EXISTS audio_member_order ON audio_members(list_id, ordinal, track_id);
        CREATE INDEX IF NOT EXISTS audio_member_track ON audio_members(track_id);
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            throw ComicError.remote("无法初始化音频资料库。")
        }
        // Upgrade in place. Existing tracks retain their IDs, digests, local
        // filenames, and resume positions. A local copy has both fields NULL.
        let migrated = try rows("SELECT 1 FROM pragma_table_info('tracks') WHERE name='source_id' LIMIT 1", []) { _ in true }
        if migrated.isEmpty {
            try transaction {
                try execute("ALTER TABLE tracks ADD COLUMN source_id TEXT", [])
                try execute("ALTER TABLE tracks ADD COLUMN remote_url TEXT", [])
                try execute("""
                    CREATE UNIQUE INDEX audio_online ON tracks(kind, source_id, remote_url)
                    WHERE source_id IS NOT NULL
                    """, [])
            }
        }
    }

    func rows<T>(_ sql: String, _ values: [Value], read: (OpaquePointer) throws -> T) throws -> [T] {
        let db = handle
        var statement: OpaquePointer?
        let failure = ComicError.remote("音频资料库读写失败，请检查可用空间后重试。")
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_parameter_count(statement) == Int32(values.count) else { throw failure }
        for (index, item) in values.enumerated() {
            let i = Int32(index + 1)
            let result: Int32
            switch item {
            case .text(let value):
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                guard let length = Int32(exactly: value.utf8.count) else { throw failure }
                result = sqlite3_bind_text(statement, i, value, length, transient)
            case .number(let value): result = sqlite3_bind_int64(statement, i, Int64(value))
            case .real(let value): result = sqlite3_bind_double(statement, i, value)
            }
            guard result == SQLITE_OK else { throw failure }
        }
        var results = [T]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: results.append(try read(statement))
            case SQLITE_DONE: return results
            default: throw failure
            }
        }
    }

    func execute(_ sql: String, _ values: [Value]) throws {
        let _: [Void] = try rows(sql, values) { _ in () }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE", [])
        do {
            let result = try body()
            try Task.checkCancellation()
            try execute("COMMIT", [])
            return result
        } catch {
            try? execute("ROLLBACK", [])
            throw error
        }
    }

    static let albumSelection = """
    SELECT album, count(*), min(nullif(artist,'')), max(nullif(artist,'')),
           coalesce(min(CASE WHEN source_id IS NULL THEN id || '.' || ext END), min(id || '.' || ext)),
           max(source_id IS NOT NULL)
    FROM tracks WHERE kind = ?
    """

    func decodeAlbum(_ row: OpaquePointer, kind: AudioKind) throws -> AudioAlbum {
        let artist = text(row, 2)
        let sample = text(row, 4)
        let parts = sample.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil,
              AudioKind.extensions.contains(String(parts[1])) else { throw ComicError.remote("专辑数据损坏。") }
        let mixed = kind == .music ? "多位艺人" : "多人演播"
        return AudioAlbum(title: text(row, 0), count: Int(sqlite3_column_int64(row, 1)),
                          sample: root.appendingPathComponent(sample), artist: artist == text(row, 3) ? artist : mixed,
                          hasOnline: sqlite3_column_int(row, 5) != 0)
    }

    func album(kind: AudioKind, title: String) throws -> AudioAlbum? {
        try rows(Self.albumSelection + " AND album = ? GROUP BY album LIMIT 1",
                 [.text(kind.rawValue), .text(title)]) { try decodeAlbum($0, kind: kind) }.first
    }

    func requirePlaylist(_ list: AudioPlaylist) throws {
        let match = try rows("SELECT 1 FROM audio_playlists WHERE id = ? AND kind = ? LIMIT 1",
                             [.text(list.id), .text(list.kind.rawValue)]) { _ in true }
        guard !match.isEmpty else { throw ComicError.remote("播放列表已变化，请返回后重试。") }
    }

    // The order belongs to this playlist, independent of playback history
    // and the track's original album. Duplicate additions keep their place.
    func append(trackID: String, to list: AudioPlaylist) throws -> Bool {
        try execute("""
            INSERT INTO audio_members(list_id, track_id, ordinal)
            SELECT ?, ?, coalesce(max(ordinal), 0) + 1 FROM audio_members WHERE list_id = ?
            ON CONFLICT(list_id, track_id) DO NOTHING
            """, [.text(list.id), .text(trackID), .text(list.id)])
        return sqlite3_changes(handle) == 1
    }

    func addAlbum(_ selected: AudioAlbum, to list: AudioPlaylist) throws -> Int {
        try transaction {
            try requirePlaylist(list)
            guard let current = try album(kind: list.kind, title: selected.title),
                  current.count == selected.count, current.sample == selected.sample else {
                throw ComicError.remote("专辑或听书已变化，请刷新后重新添加。")
            }
            var order = "", id = "", scanned = 0, added = 0
            while true {
                try Task.checkCancellation()
                let page = try rows("""
                    SELECT title_order, id FROM tracks
                    WHERE kind = ? AND album = ? AND (title_order, id) > (?, ?)
                    ORDER BY title_order, id LIMIT 48
                    """, [.text(list.kind.rawValue), .text(selected.title), .text(order), .text(id)]) {
                    (text($0, 0), text($0, 1))
                }
                guard let last = page.last else { break }
                for (_, trackID) in page {
                    if try append(trackID: trackID, to: list) { added += 1 }
                }
                scanned += page.count
                (order, id) = last
            }
            guard scanned == selected.count else { throw ComicError.remote("音频条目数量不符，添加已撤销。") }
            return added
        }
    }

    private func privateCopy(id: String, ext: String) throws -> URL? {
        guard UUID(uuidString: id) != nil, AudioKind.extensions.contains(ext) else {
            throw ComicError.remote("音频条目损坏。")
        }
        let url = root.appendingPathComponent(id + "." + ext)
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw ComicError.remote("音频副本类型异常，已停止移除。")
            }
            return url
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil // An already missing copy should not prevent removal of its metadata.
        }
    }

    enum Removal: Sendable {
        case track(AudioTrack)
        case album(AudioAlbum, AudioKind)
    }

    // Persist the cleanup list and delete the metadata in one transaction.
    // Nothing touches a file until COMMIT, including on cancellation or disk-full errors.
    func remove(_ target: Removal) throws -> Bool {
        let changed = ComicError.remote("音频列表已变化，请刷新后重新确认移除。")
        let batch = UUID().uuidString
        try transaction {
            let scope: String, values: [Value], expected: Int
            switch target {
            case .track(let track):
                scope = "kind = ? AND album = ? AND id = ?"
                values = [.text(track.kind.rawValue), .text(track.album), .text(track.id)]
                expected = 1
            case .album(let selected, let kind):
                guard let current = try album(kind: kind, title: selected.title),
                      current.count == selected.count, current.sample == selected.sample else { throw changed }
                scope = "kind = ? AND album = ?"
                values = [.text(kind.rawValue), .text(selected.title)]
                expected = current.count
            }
            // The audio_queue index provides a stable cursor even for duplicate titles.
            var order = "", id = "", removed = 0
            let sql = """
            SELECT title_order, id, ext, source_id IS NULL AND remote_url IS NULL
            FROM tracks WHERE \(scope) AND (title_order, id) > (?, ?)
            ORDER BY title_order, id LIMIT 48
            """
            while true {
                try Task.checkCancellation()
                let page = try rows(sql, values + [.text(order), .text(id)]) {
                    (text($0, 0), text($0, 1), text($0, 2), sqlite3_column_int($0, 3) != 0)
                }
                guard !page.isEmpty else { break }
                for (key, trackID, ext, local) in page {
                    if local, try privateCopy(id: trackID, ext: ext) != nil {
                        try execute("INSERT INTO audio_cleanup(id,ext,batch) VALUES(?,?,?)",
                                    [.text(trackID), .text(ext), .text(batch)])
                    }
                    try execute("DELETE FROM tracks WHERE id = ?", [.text(trackID)])
                    guard sqlite3_changes(handle) == 1 else { throw changed }
                    order = key
                    id = trackID
                    removed += 1
                }
            }
            guard removed == expected else { throw changed }
        }
        do { try cleanFiles(batch: batch); return true }
        catch { return false } // Committed. Keep unfinished entries for the next launch.
    }

    static let cleanupMessage = "已从音频资料库移除，部分本机副本未清理，重新打开 App 时将重试。"

    func cleanFiles(batch: String? = nil) throws {
        let scope = batch == nil ? "" : "batch = ? AND "
        let values: [Value] = batch.map { [.text($0)] } ?? []
        var cursor = ""
        while true {
            let page = try rows("""
                SELECT id, ext FROM audio_cleanup WHERE \(scope)id > ?
                AND NOT EXISTS (SELECT 1 FROM tracks WHERE tracks.id = audio_cleanup.id)
                ORDER BY id LIMIT 48
                """, values + [.text(cursor)]) { (text($0, 0), text($0, 1)) }
            guard let last = page.last else { return }
            for (id, ext) in page {
                if let file = try privateCopy(id: id, ext: ext) {
                    try FileManager.default.removeItem(at: file)
                }
            }
            // Retrying a page after a crash is safe. A missing file is already clean.
            let placeholders = Array(repeating: "?", count: page.count).joined(separator: ",")
            try execute("DELETE FROM audio_cleanup WHERE id IN (\(placeholders))", page.map { .text($0.0) })
            cursor = last.0
        }
    }
}

/// Only metadata lives in SQLite. A downloaded track has a private file and
/// an online track has a WebDAV connection ID and a credential-free URL.
@Observable @MainActor final class AudioCatalog {
    var failure: String?
    private(set) var revision = 0
    private let customRoot: URL?
    @ObservationIgnored private var connection: AudioDatabase?
    @ObservationIgnored private var writingAlbum = false
    @ObservationIgnored private var pendingSaves: [(AudioTrack, Double)] = []
    @ObservationIgnored private var pendingDurations: [String: (AudioTrack, Double)] = [:]

    init(root: URL? = nil) { customRoot = root }

    private var root: URL {
        get throws {
            if let customRoot { return customRoot }
            return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
                .appendingPathComponent("Audio", isDirectory: true)
        }
    }

    private func database() throws -> AudioDatabase {
        if let connection { return connection }
        let directory = try root
        let db = try AudioDatabase(root: directory, initialize: true)
        let pending = try db.rows("SELECT 1 FROM audio_cleanup LIMIT 1", []) { _ in true }
        connection = db
        if !pending.isEmpty {
            Task { [weak self] in
                do {
                    try await Task.detached(priority: .utility) {
                        try AudioDatabase(root: directory).cleanFiles()
                    }.value
                } catch { self?.failure = AudioDatabase.cleanupMessage }
            }
        }
        return db
    }

    private func rows<T>(_ sql: String, _ values: [Value], read: (OpaquePointer) throws -> T) throws -> [T] {
        try database().rows(sql, values, read: read)
    }

    private func execute(_ sql: String, _ values: [Value]) throws {
        try database().execute(sql, values)
    }

    private let selection = "SELECT id, kind, album, title, artist, ext, duration, position, source_id, remote_url FROM tracks "
    private func decode(_ row: OpaquePointer) throws -> AudioTrack {
        let id = text(row, 0), ext = text(row, 5)
        guard let kind = AudioKind(rawValue: text(row, 1)), UUID(uuidString: id) != nil,
              AudioKind.extensions.contains(ext) else { throw ComicError.remote("音频条目损坏。") }
        let url: URL, sourceID: UUID?
        if sqlite3_column_type(row, 8) == SQLITE_NULL, sqlite3_column_type(row, 9) == SQLITE_NULL {
            sourceID = nil
            url = try root.appendingPathComponent(id + "." + ext)
        } else {
            guard let source = UUID(uuidString: text(row, 8)), let remote = URL(string: text(row, 9)),
                  !remote.hasDirectoryPath, remote.pathExtension.lowercased() == ext,
                  DAVAddress.permits(remote, under: remote) else { throw ComicError.remote("在线音频地址已失效。") }
            sourceID = source
            url = remote
        }
        return AudioTrack(id: id, kind: kind, album: text(row, 2), title: text(row, 3), artist: text(row, 4),
                          url: url, duration: sqlite3_column_double(row, 6), position: sqlite3_column_double(row, 7),
                          sourceID: sourceID)
    }

    // Fixed page sizes bound both disk reads and SwiftUI work. The one extra
    // result is a lookahead, never a scan of subsequent pages.
    private func page<T>(_ sql: String, _ values: [Value], offset: Int, size: Int,
                         read: (OpaquePointer) throws -> T) throws -> AudioPage<T> {
        guard offset >= 0, offset <= Int.max - size - 1 else { throw ComicError.remote("无效的音频分页位置。") }
        var items = try rows(sql + " LIMIT ? OFFSET ?", values + [.number(size + 1), .number(offset)], read: read)
        let more = items.count > size
        if more { items.removeLast() }
        return AudioPage(items: items, next: more ? offset + size : nil)
    }

    private func clean(_ text: String) -> String {
        String(text.prefix(512)).replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }

    func albums(kind: AudioKind, query: String, offset: Int = 0) throws -> AudioPage<AudioAlbum> {
        // Search after grouping so a match on one chapter still reports the
        // whole book's chapter count. instr treats % and _ literally.
        let sql = AudioDatabase.albumSelection + """
             GROUP BY album_order, album
            HAVING max(instr(search, ?)) > 0 ORDER BY album_order, album
            """
        let db = try database()
        return try page(sql, [.text(kind.rawValue), .text(clean(query).lowercased())], offset: offset, size: 24) {
            try db.decodeAlbum($0, kind: kind)
        }
    }

    func album(kind: AudioKind, title: String) throws -> AudioAlbum? {
        try database().album(kind: kind, title: title)
    }

    func tracks(kind: AudioKind, album: String, offset: Int = 0, query: String = "") throws -> AudioPage<AudioTrack> {
        try page(selection + "WHERE kind = ? AND album = ? AND instr(search, ?) > 0 ORDER BY title_order, id",
                 [.text(kind.rawValue), .text(album), .text(clean(query).lowercased())], offset: offset, size: 48, read: decode)
    }

    func tracks(kind: AudioKind, offset: Int = 0, query: String = "") throws -> AudioPage<AudioTrack> {
        try page(selection + "WHERE kind = ? AND instr(search, ?) > 0 ORDER BY album_order, album, title_order, id",
                 [.text(kind.rawValue), .text(clean(query).lowercased())], offset: offset, size: 48, read: decode)
    }

    func track(id: String) throws -> AudioTrack? {
        try rows(selection + "WHERE id = ? LIMIT 1", [.text(id)], read: decode).first
    }

    func recent(kind: AudioKind) throws -> AudioTrack? {
        try rows(selection + "WHERE kind = ? AND source_id IS NULL AND played > 0 ORDER BY played DESC, id LIMIT 1",
                 [.text(kind.rawValue)], read: decode).first
    }

    private let listSelection = """
        SELECT id, kind, name, (SELECT count(*) FROM audio_members WHERE list_id = audio_playlists.id)
        FROM audio_playlists
        """

    private func decodePlaylist(_ row: OpaquePointer) throws -> AudioPlaylist {
        let id = text(row, 0)
        guard let kind = AudioKind(rawValue: text(row, 1)), UUID(uuidString: id) != nil else {
            throw ComicError.remote("播放列表数据损坏。")
        }
        return AudioPlaylist(id: id, kind: kind, name: text(row, 2), count: Int(sqlite3_column_int64(row, 3)))
    }

    func trackCount(kind: AudioKind) throws -> Int {
        try rows("SELECT count(*) FROM tracks WHERE kind = ?", [.text(kind.rawValue)]) {
            Int(sqlite3_column_int64($0, 0))
        }.first ?? 0
    }

    func playlists(kind: AudioKind, offset: Int = 0) throws -> AudioPage<AudioPlaylist> {
        try page(listSelection + " WHERE kind = ? ORDER BY name_order, id", [.text(kind.rawValue)],
                 offset: offset, size: 24, read: decodePlaylist)
    }

    func playlist(id: String) throws -> AudioPlaylist? {
        try rows(listSelection + " WHERE id = ? LIMIT 1", [.text(id)], read: decodePlaylist).first
    }

    private func playlistName(_ input: String, kind: AudioKind, excluding id: String) throws -> String {
        let name = clean(input)
        guard !name.isEmpty, input.count <= 512,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ComicError.remote("请填写有效的播放列表名称。")
        }
        let duplicate = try rows("SELECT 1 FROM audio_playlists WHERE kind = ? AND name = ? AND id <> ? LIMIT 1",
                                 [.text(kind.rawValue), .text(name), .text(id)]) { _ in true }
        guard duplicate.isEmpty else { throw ComicError.remote("此分类中已有同名播放列表。") }
        return name
    }

    @discardableResult
    func createPlaylist(kind: AudioKind, name: String) throws -> AudioPlaylist {
        try requireIdle()
        let id = UUID().uuidString
        let name = try playlistName(name, kind: kind, excluding: id)
        try execute("INSERT INTO audio_playlists(id,kind,name,name_order) VALUES (?,?,?,?)",
                    [.text(id), .text(kind.rawValue), .text(name), .text(naturalKey(name))])
        revision &+= 1
        return AudioPlaylist(id: id, kind: kind, name: name, count: 0)
    }

    func renamePlaylist(_ list: AudioPlaylist, name: String) throws {
        try requireIdle()
        let name = try playlistName(name, kind: list.kind, excluding: list.id)
        let db = try database()
        try db.execute("UPDATE audio_playlists SET name = ?, name_order = ? WHERE id = ? AND kind = ?",
                       [.text(name), .text(naturalKey(name)), .text(list.id), .text(list.kind.rawValue)])
        guard sqlite3_changes(db.handle) == 1 else { throw ComicError.remote("播放列表已删除。") }
        revision &+= 1
    }

    func deletePlaylist(_ list: AudioPlaylist) throws {
        try requireIdle()
        let db = try database()
        // Only membership rows cascade. Files, online references and progress
        // are owned by tracks, never by the user's lists.
        try db.execute("DELETE FROM audio_playlists WHERE id = ? AND kind = ?", [.text(list.id), .text(list.kind.rawValue)])
        guard sqlite3_changes(db.handle) == 1 else { throw ComicError.remote("播放列表已删除。") }
        revision &+= 1
    }

    func tracks(in list: AudioPlaylist, offset: Int = 0) throws -> AudioPage<AudioTrack> {
        try page(selection + "JOIN audio_members ON track_id = id WHERE kind = ? AND list_id = ? ORDER BY ordinal, track_id",
                 [.text(list.kind.rawValue), .text(list.id)], offset: offset, size: 48, read: decode)
    }

    private func memberOrdinal(_ track: AudioTrack, in list: AudioPlaylist) throws -> Int? {
        guard list.kind == track.kind else { return nil }
        return try rows("""
            SELECT m.ordinal FROM audio_members m
            JOIN audio_playlists p ON p.id = m.list_id
            JOIN tracks t ON t.id = m.track_id AND t.kind = p.kind
            WHERE m.list_id = ? AND m.track_id = ? AND p.kind = ? LIMIT 1
            """, [.text(list.id), .text(track.id), .text(list.kind.rawValue)]) { Int(sqlite3_column_int64($0, 0)) }.first
    }

    func contains(_ track: AudioTrack, in list: AudioPlaylist) throws -> Bool {
        try memberOrdinal(track, in: list) != nil
    }

    @discardableResult
    func add(_ track: AudioTrack, to list: AudioPlaylist) throws -> Bool {
        try requireIdle()
        let db = try database()
        try db.requirePlaylist(list)
        guard track.kind == list.kind, try self.track(id: track.id)?.kind == list.kind else {
            throw ComicError.remote("请选择当前分类中仍可用的音频。")
        }
        let added = try db.append(trackID: track.id, to: list)
        if added { revision &+= 1 }
        return added
    }

    func remove(_ track: AudioTrack, from list: AudioPlaylist) throws {
        try requireIdle()
        guard try contains(track, in: list) else { throw ComicError.remote("该音频不在播放列表中。") }
        try execute("DELETE FROM audio_members WHERE list_id = ? AND track_id = ?", [.text(list.id), .text(track.id)])
        revision &+= 1
    }

    func move(_ track: AudioTrack, in list: AudioPlaylist, forward: Bool) throws {
        try requireIdle()
        let db = try database()
        let moved = try db.transaction {
            guard let here = try memberOrdinal(track, in: list) else { throw ComicError.remote("该音频不在播放列表中。") }
            let comparison = forward ? ">" : "<"
            let order = forward ? "ordinal, track_id" : "ordinal DESC, track_id DESC"
            let neighbor = try rows("""
                SELECT track_id, ordinal FROM audio_members
                WHERE list_id = ? AND (ordinal, track_id) \(comparison) (?, ?)
                ORDER BY \(order) LIMIT 1
                """, [.text(list.id), .number(here), .text(track.id)]) { (text($0, 0), Int(sqlite3_column_int64($0, 1))) }.first
            guard let (other, there) = neighbor else { return false }
            try db.execute("""
                UPDATE audio_members SET ordinal = CASE WHEN track_id = ? THEN ? ELSE ? END
                WHERE list_id = ? AND track_id IN (?,?)
                """, [.text(track.id), .number(there), .number(here), .text(list.id), .text(track.id), .text(other)])
            guard sqlite3_changes(db.handle) == 2 else { throw ComicError.remote("排序失败，请重试。") }
            return true
        }
        if moved { revision &+= 1 }
    }

    func neighbor(of track: AudioTrack, forward: Bool, shuffle: Bool = false, wrap: Bool = false,
                  playlist: AudioPlaylist? = nil) throws -> AudioTrack? {
        let base: String, scope: [Value], key: String, cursor: Value
        if let list = playlist {
            // A deleted playlist or a removed current item ends the queue.
            guard let ordinal = try memberOrdinal(track, in: list) else { return nil }
            base = selection + "JOIN audio_members ON track_id = id WHERE kind = ? AND source_id IS NULL AND list_id = ? "
            scope = [.text(list.kind.rawValue), .text(list.id)]
            key = "ordinal"
            cursor = .number(ordinal)
        } else {
            base = selection + "WHERE kind = ? AND source_id IS NULL AND album = ? "
            scope = [.text(track.kind.rawValue), .text(track.album)]
            key = "title_order"
            cursor = .text(naturalKey(track.title))
        }
        if shuffle {
            let random = try rows(base + "AND id <> ? ORDER BY random(), id LIMIT 1",
                                  scope + [.text(track.id)], read: decode).first
            if let random { return random }
            return wrap ? try self.track(id: track.id) : nil
        }
        let compare = forward ? ">" : "<"
        let order = forward ? "ORDER BY \(key), id LIMIT 1" : "ORDER BY \(key) DESC, id DESC LIMIT 1"
        let sql = base + "AND (\(key), id) \(compare) (?, ?) " + order
        if let next = try rows(sql, scope + [cursor, .text(track.id)], read: decode).first {
            return next
        }
        return wrap ? try rows(base + order, scope, read: decode).first : nil
    }

    func save(_ track: AudioTrack, position: Double) throws {
        guard position.isFinite else { throw ComicError.remote("无效的播放位置。") }
        if writingAlbum {
            // Avoid making the UI wait on the background write lock. Preserve the
            // latest position per track and the order of playback changes.
            pendingSaves.removeAll { $0.0.id == track.id }
            pendingSaves.append((track, position))
            return
        }
        // A sequence, rather than a timestamp, keeps rapid track changes in order.
        try execute("""
            UPDATE tracks SET position = CASE WHEN duration > 0 THEN min(duration, max(0, ?1)) ELSE max(0, ?1) END,
            played = (SELECT coalesce(max(played), 0) + 1 FROM tracks WHERE kind = ?)
            WHERE id = ? AND kind = ?
            """, [.real(position), .text(track.kind.rawValue), .text(track.id), .text(track.kind.rawValue)])
    }

    func updateDuration(_ track: AudioTrack, seconds: Double) throws {
        guard seconds.isFinite, seconds > 0 else { throw ComicError.remote("无效的音频时长。") }
        if writingAlbum {
            pendingDurations[track.id] = (track, seconds)
            return
        }
        try execute("""
            UPDATE tracks SET duration = ?1, position = min(position, ?1)
            WHERE id = ? AND kind = ? AND duration <> ?1
            """, [.real(seconds), .text(track.id), .text(track.kind.rawValue)])
    }

    #if !os(iOS)
    // Used only by migration checks to seed pre-download-only catalog rows.
    @discardableResult
    func insertOnline(_ item: DAVItem, source: DAVSource, kind: AudioKind, album: String) throws -> AudioTrack {
        try requireIdle()
        let url = item.url.absoluteURL
        let ext = url.pathExtension.lowercased()
        guard !item.folder, !url.hasDirectoryPath, (item.bytes ?? 1) > 0,
              AudioKind.extensions.contains(ext), DAVAddress.permits(source.root, under: source.root),
              DAVAddress.permits(url, under: source.root), url.standardized.path != source.root.standardized.path else {
            throw ComicError.remote("请选择当前 WebDAV 连接中的有效音频。")
        }
        let sourceID = source.id.uuidString
        if let existing = try rows(selection + "WHERE kind = ? AND source_id = ? AND remote_url = ? LIMIT 1",
                                   [.text(kind.rawValue), .text(sourceID), .text(url.absoluteString)], read: decode).first {
            return existing
        }
        let title = clean(url.deletingPathExtension().lastPathComponent)
        let parent = clean(url.deletingLastPathComponent().lastPathComponent)
        var name = clean(album)
        if name.isEmpty { name = validFileName(parent) ? parent : clean(source.name) }
        if name.isEmpty { name = "在线" + kind.rawValue }
        guard !title.isEmpty else { throw ComicError.remote("无法识别音频名称。") }
        let id = UUID().uuidString
        // Preserve the legacy non-null digest constraint without putting a
        // server URL in the local file hash index.
        try execute("""
            INSERT INTO tracks(id,kind,digest,ext,album,album_order,title,title_order,artist,search,duration,source_id,remote_url)
            VALUES (?,?,?,?,?,?,?,?,'',?,0,?,?)
            """, [.text(id), .text(kind.rawValue), .text("dav:" + id), .text(ext), .text(name), .text(naturalKey(name)),
                  .text(title), .text(naturalKey(title)), .text((name + "\n" + title).lowercased()),
                  .text(sourceID), .text(url.absoluteString)])
        revision &+= 1
        return AudioTrack(id: id, kind: kind, album: name, title: title, artist: "", url: url,
                          duration: 0, position: 0, sourceID: source.id)
    }

    #endif

    @discardableResult func insert(file: URL, digest: String, kind: AudioKind, album: String,
                                   title: String, artist: String, duration: Double) throws -> AudioTrack {
        try requireIdle()
        let ext = file.pathExtension.lowercased()
        let hash = digest.lowercased()
        guard file.isFileURL, AudioKind.extensions.contains(ext), duration.isFinite, duration > 0,
              hash.utf8.count == 64, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw ComicError.remote("无效的音频文件。")
        }
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
              size > 0, size <= AudioKind.byteLimit else { throw ComicError.remote("音频文件为空或超过 1 GB。") }
        let manager = FileManager.default
        let key: [Value] = [.text(kind.rawValue), .text(hash)]
        if let existing = try rows(selection + "WHERE kind = ? AND digest = ? LIMIT 1", key, read: decode).first {
            if !manager.fileExists(atPath: existing.url.path) {
                try manager.moveItem(at: file, to: existing.url)
                revision &+= 1
            }
            return existing
        }
        let id = UUID().uuidString
        let destination = try root.appendingPathComponent(id + "." + ext)
        let album = clean(album), artist = clean(artist), title = clean(title)
        guard !album.isEmpty, !title.isEmpty else { throw ComicError.remote("请填写专辑和音频名称。") }
        let search = [album, title, artist].joined(separator: "\n").lowercased()
        try manager.moveItem(at: file, to: destination)
        do {
            try execute("""
                INSERT INTO tracks(id,kind,digest,ext,album,album_order,title,title_order,artist,search,duration)
                VALUES (?,?,?,?,?,?,?,?,?,?,?)
                """, [.text(id)] + key + [.text(ext), .text(album), .text(naturalKey(album)),
                      .text(title), .text(naturalKey(title)), .text(artist), .text(search), .real(duration)])
        } catch {
            try? manager.moveItem(at: destination, to: file)
            throw error
        }
        revision &+= 1
        return AudioTrack(id: id, kind: kind, album: album, title: title, artist: artist,
                          url: destination, duration: duration, position: 0)
    }

    private func requireIdle() throws {
        guard !writingAlbum else { throw ComicError.remote("正在更新音频资料库，请稍后重试。") }
    }

    private func didRemove(cleaned: Bool) throws {
        revision &+= 1
        guard cleaned else { throw ComicError.remote(AudioDatabase.cleanupMessage) }
    }

    func remove(_ track: AudioTrack) throws {
        try requireIdle()
        try didRemove(cleaned: database().remove(.track(track)))
    }

    func remove(_ album: AudioAlbum, kind: AudioKind, expectedRevision: Int) async throws {
        guard revision == expectedRevision else {
            throw ComicError.remote("音频列表已变化，请刷新后重新确认移除。")
        }
        let cleaned = try await writeAlbum { try $0.remove(.album(album, kind)) }
        try didRemove(cleaned: cleaned)
    }

    @discardableResult
    func addAlbum(_ album: AudioAlbum, to list: AudioPlaylist) async throws -> Int {
        let added = try await writeAlbum { try $0.addAlbum(album, to: list) }
        if added > 0 { revision &+= 1 }
        return added
    }

    private func writeAlbum<T: Sendable>(_ work: @escaping @Sendable (AudioDatabase) throws -> T) async throws -> T {
        try requireIdle()
        try Task.checkCancellation()
        let directory = try database().root
        writingAlbum = true
        defer {
            writingAlbum = false
            for (track, duration) in pendingDurations.values {
                do { try updateDuration(track, seconds: duration) }
                catch { failure = "保存音频时长失败。" + error.localizedDescription }
            }
            pendingDurations.removeAll()
            for (track, position) in pendingSaves {
                do { try save(track, position: position) }
                catch { failure = "保存播放进度失败。" + error.localizedDescription }
            }
            pendingSaves.removeAll()
        }
        let worker = Task.detached(priority: .userInitiated) {
            try work(AudioDatabase(root: directory))
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }
}
