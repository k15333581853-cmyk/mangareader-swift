import Foundation
import SQLite3

@main enum AudioCatalogCheck {
    static func check(_ ok: Bool, line: UInt = #line) {
        precondition(ok, "Audio catalog assertion failed on line \(line)")
    }

    static func fixtureSQL(_ sql: String, root: URL) {
        var connection: OpaquePointer?
        check(sqlite3_open(root.appendingPathComponent("Catalog.sqlite").path, &connection) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        check(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK)
    }

    @MainActor static func checkUpgrade(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let copy = root.appendingPathComponent(id + ".m4a")
        try Data("legacy".utf8).write(to: copy)
        fixtureSQL("""
            CREATE TABLE tracks(
                id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, digest TEXT NOT NULL, ext TEXT NOT NULL,
                album TEXT NOT NULL, album_order TEXT NOT NULL, title TEXT NOT NULL, title_order TEXT NOT NULL,
                artist TEXT NOT NULL, search TEXT NOT NULL, duration REAL NOT NULL, position REAL NOT NULL DEFAULT 0,
                played INTEGER NOT NULL DEFAULT 0, UNIQUE(kind, digest)
            );
            INSERT INTO tracks VALUES('\(id)','听书','old','m4a','旧书','旧书','序章','序章','','旧书',100,42.5,9);
            """, root: root)
        let db = AudioCatalog(root: root)
        let old = try db.recent(kind: .book)!
        check(old.id == id && old.sourceID == nil && old.position == 42.5 && old.url == copy)
        let list = try db.createPlaylist(kind: .book, name: "重听")
        check(try db.add(old, to: list))
        let reopened = AudioCatalog(root: root)
        check(try reopened.tracks(in: list).items == [old])
        check(try Data(contentsOf: copy) == Data("legacy".utf8))
        print("PASS: in-place audio catalog migration preserves files, IDs and progress")
    }

    @MainActor static func checkOnline(_ db: AudioCatalog, root: URL, local: AudioTrack) async throws {
        let fm = FileManager.default
        let origin = try DAVAddress.root("https://audio.example/dav")
        let source = DAVSource(name: "云端书架", root: origin, username: "not-part-of-a-track")
        let url = origin.appendingPathComponent("云端原声/01 晨风.MP3")
        let item = DAVItem(url: url, name: "01 晨风.MP3", folder: false, bytes: nil)
        let initial = db.revision
        let online = try db.insertOnline(item, source: source, kind: .music, album: " ")
        check(online.sourceID == source.id && online.url == url && online.duration == 0)
        check(online.title == "01 晨风" && online.album == "云端原声")
        let sample = try db.album(kind: .music, title: online.album)!
        check(sample.hasOnline && !fm.fileExists(atPath: sample.sample.path))
        check(try db.insertOnline(item, source: source, kind: .music, album: "新名称") == online)
        check(db.revision == initial + 1)
        let audiobook = try db.insertOnline(item, source: source, kind: .book, album: "云端原声")
        var another = source
        another.id = UUID()
        let partner = try db.insertOnline(item, source: another, kind: .music, album: local.album)
        check(partner.id != online.id && audiobook.id != online.id && partner.id != audiobook.id)
        let mixed = try db.album(kind: local.kind, title: local.album)!
        check(mixed.hasOnline && mixed.sample == local.url)
        let revision = db.revision
        for path in ["https://reader:secret@audio.example/dav/a.mp3", "https://audio.example/dav/a.mp3?token=abc",
                     "https://audio.example/dav/a.mp3#fragment", "https://elsewhere.example/dav/a.mp3",
                     "https://audio.example/dav-other/a.mp3", "https://audio.example/dav/%2Fother.mp3",
                     "https://audio.example/dav/../outside.mp3", "https://audio.example/dav/other.txt",
                     "file:///tmp/other.mp3"] {
            let invalid = DAVItem(url: URL(string: path)!, name: "a.mp3", folder: false, bytes: nil)
            check((try? db.insertOnline(invalid, source: source, kind: .music, album: "")) == nil)
        }
        let folder = DAVItem(url: item.url, name: item.name, folder: true, bytes: nil)
        check((try? db.insertOnline(folder, source: source, kind: .music, album: "")) == nil)
        var unsafe = source
        unsafe.root = URL(string: "https://user:pass@audio.example/dav/")!
        check((try? db.insertOnline(item, source: unsafe, kind: .book, album: "")) == nil)
        check((try? db.updateDuration(online, seconds: .infinity)) == nil)
        check((try? db.updateDuration(online, seconds: 0)) == nil)
        try db.save(online, position: 14.5)
        check(try db.track(id: online.id)?.position == 14.5)
        try db.updateDuration(online, seconds: 47)
        try db.save(online, position: 35.25)
        check(db.revision == revision)
        let reopened = AudioCatalog(root: root)
        check(try reopened.recent(kind: .music)?.sourceID == nil)
        let saved = try reopened.track(id: online.id)!
        check(saved.id == online.id && saved.url == url && saved.sourceID == source.id)
        check(saved.position == 35.25 && saved.duration == 47)
        try db.updateDuration(online, seconds: 32)
        check(try reopened.track(id: online.id)?.position == 32)
        let list = try db.createPlaylist(kind: .music, name: "云端与本机")
        check(try db.add(local, to: list))
        check(try db.add(online, to: list))
        check(try db.neighbor(of: local, forward: true, playlist: list) == nil)

        // A file with the would-be local UUID path is unrelated to the online
        // reference. Both single-item and whole-album deletion must ignore it.
        let sentinel = Data("unrelated".utf8)
        try sentinel.write(to: sample.sample)
        try db.remove(online)
        check(try Data(contentsOf: sample.sample) == sentinel)
        check(try reopened.playlist(id: list.id)?.count == 1)
        check(try reopened.track(id: online.id) == nil)
        check(try reopened.track(id: audiobook.id) == audiobook)
        check(try reopened.track(id: partner.id) == partner)
        let restored = try db.insertOnline(item, source: source, kind: .music, album: "")
        check(restored.id != online.id && restored.position == 0)
        check(try !db.contains(restored, in: list))
        let replacement = try db.album(kind: .music, title: online.album)!
        try sentinel.write(to: replacement.sample)
        try await db.remove(replacement, kind: .music, expectedRevision: db.revision)
        check(try Data(contentsOf: replacement.sample) == sentinel)
        check(try db.album(kind: .music, title: restored.album) == nil)
        check(try db.contains(local, in: list))
        check(fm.fileExists(atPath: local.url.path))
        print("PASS: legacy DAV records stay removable, keep progress and are excluded from resume and next-track playback")
    }

    @MainActor static func checkLists(_ db: AudioCatalog, root: URL, album: AudioAlbum,
                                       end: AudioTrack, other: AudioTrack, song: AudioTrack) async throws -> AudioPlaylist {
        for index in (1...26).reversed() {
            try db.createPlaylist(kind: .book, name: "清单\(index)")
        }
        let first = try db.playlists(kind: .book)
        let more = try db.playlists(kind: .book, offset: first.next!)
        check(first.next == 24 && first.items.count == 24 && more.next == nil)
        check(more.items.map(\.name) == ["清单25", "清单26"])
        check((try? db.playlists(kind: .music, offset: -1)) == nil)
        check((try? db.createPlaylist(kind: .book, name: "  \n")) == nil)
        check((try? db.createPlaylist(kind: .book, name: " 清单1 ")) == nil)
        let list = first.items[0]
        try db.renamePlaylist(list, name: "  跨书收听  ")
        check(try db.playlist(id: list.id)?.name == "跨书收听")
        check((try? db.renamePlaylist(list, name: "清单2")) == nil)
        let music = try db.createPlaylist(kind: .music, name: "跨书收听")
        check(try db.add(song, to: music))
        check((try? db.add(song, to: list)) == nil)
        check((try? db.add(other, to: music)) == nil)
        check(try !db.contains(song, in: list))
        check((try? await db.addAlbum(album, to: music)) == nil)
        check(try db.add(other, to: list))
        let initial = db.revision
        check(try !db.add(other, to: list))
        fixtureSQL("""
            CREATE TRIGGER stop_add BEFORE INSERT ON audio_members
            WHEN NEW.track_id = '\(end.id)' BEGIN SELECT RAISE(ABORT,'fixture'); END;
            """, root: root)
        check((try? await db.addAlbum(album, to: list)) == nil)
        fixtureSQL("DROP TRIGGER stop_add", root: root)
        check(db.revision == initial)
        check(try db.playlist(id: list.id)?.count == 1)
        check(try await db.addAlbum(album, to: list) == 109)
        check(try await db.addAlbum(album, to: list) == 0)
        check(db.revision == initial + 1)
        check(try db.playlist(id: list.id)?.count == 110)
        check(try db.tracks(kind: .book, query: "%_").next == 48)
        check(try db.tracks(kind: .book, query: "最后一章").items.map(\.id) == [end.id])
        check((try? db.tracks(in: list, offset: .max)) == nil)
        let a = try db.tracks(in: list)
        let b = try db.tracks(in: list, offset: a.next!)
        let c = try db.tracks(in: list, offset: b.next!)
        check(a.next == 48 && b.next == 96 && c.next == nil && c.items.count == 14)
        check(a.items.first?.id == other.id && c.items.last?.id == end.id)
        check(try db.neighbor(of: other, forward: true, playlist: list)?.album == album.title)
        check(try db.neighbor(of: other, forward: false, wrap: true, playlist: list)?.id == end.id)
        check(try db.neighbor(of: end, forward: true, playlist: list) == nil)
        check(try db.neighbor(of: end, forward: true, wrap: true, playlist: list)?.id == other.id)
        check(try db.neighbor(of: other, forward: true, shuffle: true, playlist: list)?.album == album.title)
        let left = a.items.last!, right = b.items.first!
        check(try db.neighbor(of: left, forward: true, playlist: list) == right)
        try db.move(left, in: list, forward: true)
        check(try db.tracks(in: list).items.last == right)
        let reopened = AudioCatalog(root: root)
        check(try reopened.tracks(in: list, offset: 48).items.first == left)
        check(try reopened.neighbor(of: left, forward: false, playlist: list) == right)
        try db.move(left, in: list, forward: false)
        check(try db.neighbor(of: left, forward: true, playlist: list) == right)
        let secondary = more.items[0]
        check(try db.add(other, to: secondary))
        check(try db.add(end, to: secondary))
        try db.remove(other, from: secondary)
        check(try !db.contains(other, in: secondary))
        check(try db.neighbor(of: other, forward: true, wrap: true, playlist: secondary) == nil)
        check(try db.track(id: other.id)?.position == 17)
        check(try db.contains(other, in: list))
        try db.deletePlaylist(secondary)
        check(try reopened.playlist(id: secondary.id) == nil)
        check(try db.neighbor(of: end, forward: true, shuffle: true, wrap: true, playlist: secondary) == nil)
        check((try? db.add(end, to: secondary)) == nil)
        check(try db.track(id: end.id) == end)
        check(FileManager.default.fileExists(atPath: end.url.path))
        print("PASS: playlist CRUD, scoped duplicates, search, bulk rollback, cross-book paging, ordering and navigation")
        return list
    }

    @MainActor static func checkFolders() async throws {
        let root = try DAVAddress.root("https://library.example/audio")
        func entry(_ name: String, in parent: URL, folder: Bool = false) -> DAVItem {
            DAVItem(url: parent.appendingPathComponent(name, isDirectory: folder),
                    name: name, folder: folder, bytes: nil)
        }
        let book = entry("长篇 小说", in: root, folder: true)
        let volume = entry("第一卷", in: book.url, folder: true)
        let denied = entry("失效目录", in: book.url, folder: true)
        let empty = entry("空目录", in: root, folder: true)
        let other = entry("短篇", in: root, folder: true)
        let single = entry("独立歌曲.flac", in: root)

        // Include a repeated WebDAV response and chapters arriving out of order.
        let xml = "<d:multistatus xmlns:d=\"DAV:\">" + ["10.MP3", "2.m4b", "2.m4b", "cover.jpg", "info.txt"].map {
            "<d:response><d:href>\($0)</d:href><d:propstat><d:prop><d:resourcetype/></d:prop>" +
            "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
        }.joined() + "</d:multistatus>"
        let chapters = try DAVListing(parent: volume.url, root: root).decode(Data(xml.utf8))
        var events = [String]()
        await DAVAudioImport.extract([book, empty, other, single], album: " ") { url in
            events.append("read " + url.lastPathComponent)
            switch url {
            case book.url: return [denied, volume, entry("结语.wav", in: url)]
            case volume.url: return chapters
            case denied.url: throw ComicError.remote("无法打开")
            case empty.url: return []
            case other.url: return [entry("1.aac", in: url)]
            default: preconditionFailure("Unexpected folder")
            }
        } file: { item, name in
            precondition(!item.folder)
            events.append(name + "/" + item.name)
        } failed: { folder, _ in
            events.append("failed " + folder.name)
        }
        precondition(events == ["read 长篇 小说", "read 失效目录", "failed 失效目录", "read 第一卷",
                                "长篇 小说/2.m4b", "长篇 小说/10.MP3", "长篇 小说/结语.wav", "read 空目录",
                                "read 短篇", "短篇/1.aac", "/独立歌曲.flac"], "\(events)")
        events.removeAll()
        await DAVAudioImport.extract([book, single], album: " 合集 ") { _ in [single] }
            file: { _, name in events.append(name) }
            failed: { item, _ in events.append("blocked " + item.name) }
        precondition(events == ["blocked 长篇 小说", "合集"])
        let task = Task { @MainActor in
            var count = 0
            await DAVAudioImport.extract([volume, other], album: "合集") { _ in chapters }
                file: { _, name in
                    precondition(name == "合集")
                    count += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                } failed: { _, _ in preconditionFailure("Cancellation reported as a failure") }
            return count
        }
        let count = await task.value
        precondition(count == 1)
        print("PASS: selected DAV folders, nested audio extraction, grouping, filtering, failures and cancellation")
    }

    @MainActor static func main() async throws {
        try await checkFolders()
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try checkUpgrade(staging.appendingPathComponent("Legacy", isDirectory: true))
        let library = staging.appendingPathComponent("Audio", isDirectory: true)
        let db = AudioCatalog(root: library)

        // Fixtures exercise the catalog after metadata validation, not a decoder.
        func add(_ serial: Int, _ kind: AudioKind, _ album: String, _ title: String,
                 artist: String = "演播室") throws -> AudioTrack {
            let copy = staging.appendingPathComponent(UUID().uuidString + ".M4A")
            try Data("fixture-\(serial)".utf8).write(to: copy)
            defer { if fm.fileExists(atPath: copy.path) { try? fm.removeItem(at: copy) } }
            let digest = String(format: "%064x", CUnsignedInt(serial))
            return try db.insert(file: copy, digest: digest, kind: kind, album: album,
                                 title: title, artist: artist, duration: 120.5)
        }
        let album = "北岸邮局"
        let one = try add(1, .book, album, "第1章", artist: "Anna")
        let two = try add(2, .book, album, "第2章", artist: "李 100%")
        for index in (3...51).reversed() { _ = try add(index, .book, album, "第\(index)章") }
        let first = try db.tracks(kind: .book, album: album)
        check(first.next == 48 && first.items.count == 48)
        check(try db.trackCount(kind: .book) == 51)
        check(try db.trackCount(kind: .music) == 0)
        check(try db.tracks(kind: .book, album: album, query: "第50章").items.map(\.title) == ["第50章"])
        let second = try db.tracks(kind: .book, album: album, offset: first.next!)
        check(second.next == nil && second.items.count == 3)
        check((first.items + second.items).map(\.title) == (1...51).map { "第\($0)章" })
        check(try db.albums(kind: .book, query: "ANNA").items.first?.count == 51)
        check(try db.albums(kind: .book, query: "%").items.first?.artist == "多人演播")
        check(try db.albums(kind: .book, query: "_").items.isEmpty)
        check(try db.albums(kind: .book, query: "第23章").items.first?.title == album)
        check(try db.albums(kind: .music, query: "").items.isEmpty)
        check(try db.neighbor(of: one, forward: true) == two)
        check(try db.neighbor(of: two, forward: false) == one)
        check(try db.neighbor(of: one, forward: false) == nil)
        check(try db.neighbor(of: one, forward: false, wrap: true) == second.items.last)
        check(try db.neighbor(of: second.items.last!, forward: true, wrap: true) == one)
        check(try db.neighbor(of: first.items.last!, forward: true) == second.items.first)
        check(try db.neighbor(of: one, forward: true, shuffle: true)?.id != one.id)
        check((try? db.albums(kind: .book, query: "", offset: -1)) == nil)
        check((try? db.tracks(kind: .book, album: album, offset: .max)) == nil)

        let song = try add(1, .music, album, "音乐")
        check(song.url != one.url && song.id != one.id && song.url.pathExtension == "m4a")
        check(try db.neighbor(of: song, forward: true) == nil)
        check(try db.neighbor(of: song, forward: false, shuffle: true, wrap: true) == song)
        for index in (1...26).reversed() { _ = try add(60 + index, .music, "音乐\(index)", "同名曲目") }
        let section = try db.albums(kind: .music, query: "同名曲目")
        check(section.items.count == 24 && section.next == 24)
        let more = try db.albums(kind: .music, query: "同名曲目", offset: section.next!)
        check(more.next == nil && more.items.map(\.title) == ["音乐25", "音乐26"])

        let revision = db.revision
        check(try db.recent(kind: .book) == nil)
        try db.save(one, position: 38.75)
        try db.save(two, position: 200)
        try db.save(song, position: -5)
        check(try db.recent(kind: .book)?.position == 120.5)
        check(try db.recent(kind: .music)?.position == 0)
        check((try? db.save(one, position: .nan)) == nil)
        check(db.revision == revision)
        let duplicate = try add(1, .book, "更名", "新的标题")
        check(duplicate.id == one.id && duplicate.album == album && duplicate.position == 38.75)
        check(db.revision == revision)
        let reopened = AudioCatalog(root: library)
        check(try reopened.recent(kind: .book)?.id == two.id)
        check(try reopened.recent(kind: .music)?.id == song.id)
        try fm.removeItem(at: one.url)
        check(try add(1, .book, album, "第1章") == duplicate)
        check(fm.fileExists(atPath: one.url.path) && db.revision == revision + 1)
        try db.remove(two)
        check(try db.track(id: two.id) == nil)
        check(try db.recent(kind: .book)?.id == one.id)
        check(try db.albums(kind: .book, query: album).items.first?.count == 50)
        check(!fm.fileExists(atPath: two.url.path))
        let forged = AudioTrack(id: one.id, kind: one.kind, album: album, title: one.title, artist: one.artist,
                                url: song.url, duration: one.duration, position: 0)
        try db.remove(forged)
        check(fm.fileExists(atPath: song.url.path))
        check(!fm.fileExists(atPath: one.url.path))
        print("PASS: audio import identity, album search and paging, queue order, resume, restore and scoped removal")

        // A chapter search still confirms the entire, exactly named book.
        let longBook = "归途 %_"
        let firstChapter = try add(1001, .book, longBook, "序章")
        for n in 2...108 { _ = try add(1000 + n, .book, longBook, "同名章节") }
        let end = try add(1109, .book, longBook, "最后一章")
        let other = try add(1110, .book, longBook + "续", "保留章节")
        let sameName = try add(1001, .music, longBook, "保留歌曲")
        try db.save(other, position: 17)
        try db.save(firstChapter, position: 35)
        try db.save(sameName, position: 66)
        let found = try db.albums(kind: .book, query: "最后一章").items[0]
        check(found.count == 109 && found.title == longBook)
        check(try db.album(kind: .book, title: longBook) == found)
        check(try db.album(kind: .book, title: "归途") == nil)
        let list = try await checkLists(db, root: library, album: found, end: end, other: other, song: sameName)
        let before = db.revision
        func rejected(_ target: AudioAlbum, revision: Int) async throws {
            do {
                try await db.remove(target, kind: .book, expectedRevision: revision)
                preconditionFailure("Invalid removal was accepted")
            } catch {}
            check(db.revision == before)
            check(try db.album(kind: .book, title: longBook) == found)
            check(try db.track(id: firstChapter.id)?.position == 35)
            check(fm.fileExists(atPath: firstChapter.url.path))
        }
        try await rejected(found, revision: before - 1)
        try await rejected(AudioAlbum(title: longBook, count: 108, sample: found.sample, artist: found.artist),
                           revision: before)
        try await rejected(AudioAlbum(title: longBook, count: 109, sample: sameName.url, artist: found.artist),
                           revision: before)

        // Abort after two full pages. Neither the DB nor any files may be partially removed.
        fixtureSQL("""
            CREATE TRIGGER stop_removal BEFORE DELETE ON tracks
            WHEN OLD.id = '\(end.id)' BEGIN SELECT RAISE(ABORT,'fixture'); END;
            """, root: library)
        try await rejected(found, revision: before)
        fixtureSQL("DROP TRIGGER stop_removal", root: library)
        check(try reopened.playlist(id: list.id)?.count == 110)
        check(try reopened.album(kind: .book, title: longBook)?.count == 109)
        check(fm.fileExists(atPath: end.url.path))
        try fm.removeItem(at: end.url)
        try await db.remove(found, kind: .book, expectedRevision: before)
        check(db.revision == before + 1)
        check(try reopened.playlist(id: list.id)?.count == 1)
        check(try reopened.tracks(in: list).items.map(\.id) == [other.id])
        check(try db.albums(kind: .book, query: "最后一章").items.isEmpty)
        check(try db.tracks(kind: .book, album: longBook).items.isEmpty)
        check(try reopened.album(kind: .book, title: longBook) == nil)
        check(try db.recent(kind: .book)?.id == other.id)
        check(try db.track(id: other.id)?.position == 17)
        check(try db.recent(kind: .music)?.id == sameName.id)
        check(try db.track(id: sameName.id)?.position == 66)
        check(fm.fileExists(atPath: sameName.url.path) && fm.fileExists(atPath: other.url.path))
        check(!fm.fileExists(atPath: found.sample.path) && !fm.fileExists(atPath: firstChapter.url.path))
        let importedAgain = try add(1001, .book, longBook, "序章")
        check(importedAgain.id != firstChapter.id && importedAgain.position == 0)
        check(try !db.contains(importedAgain, in: list))
        let music = try db.album(kind: .music, title: longBook)!
        try await db.remove(music, kind: .music, expectedRevision: db.revision)
        check(try db.playlists(kind: .music).items.first?.count == 0)
        check(try db.album(kind: .music, title: longBook) == nil)
        check(try db.album(kind: .book, title: longBook)?.count == 1)
        check(!fm.fileExists(atPath: sameName.url.path) && fm.fileExists(atPath: importedAgain.url.path))
        check(try db.track(id: song.id) != nil)
        print("PASS: exact scoped album deletion, search, 109 chapters, stale confirmation, rollback and reimport")

        // Force a post-commit failure, then simulate a process restart with an uncleaned private copy.
        let interrupted = try add(1120, .music, "中断清理", "歌曲")
        let checkpoint = db.revision
        fixtureSQL("CREATE TRIGGER stop_cleanup BEFORE DELETE ON audio_cleanup BEGIN SELECT RAISE(ABORT,'fixture'); END;", root: library)
        do {
            try db.remove(interrupted)
            preconditionFailure("Failed cleanup was reported as success")
        } catch { check(error.localizedDescription.contains("重试")) }
        check(db.revision == checkpoint + 1)
        check(try db.track(id: interrupted.id) == nil)
        fixtureSQL("DROP TRIGGER stop_cleanup", root: library)
        try Data("private copy".utf8).write(to: interrupted.url)
        let cold = AudioCatalog(root: library)
        check(try cold.album(kind: .music, title: "中断清理") == nil)
        for _ in 0..<200 where fm.fileExists(atPath: interrupted.url.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        check(!fm.fileExists(atPath: interrupted.url.path))
        check(try cold.track(id: importedAgain.id) == importedAgain)
        check(fm.fileExists(atPath: song.url.path))
        print("PASS: audio cleanup failure, revision notification and restart recovery")
        try await checkOnline(db, root: library, local: song)
    }
}
