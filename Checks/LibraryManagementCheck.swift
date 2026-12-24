import Foundation
import SwiftData

@main @MainActor enum LibraryManagementCheck {
    static func main() throws {
        let fs = FileManager.default
        let base = URL(fileURLWithPath: CommandLine.arguments[1])
        let configuration = ModelConfiguration(url: base.appending(path: "store.sqlite"))
        let container = try ModelContainer(for: LibraryEntry.self, configurations: configuration)
        let store = try LibraryStore(container: container)
        #if MANAGEMENT_SEED
        let context = ModelContext(container)
        let name = "LibraryMigration-" + UUID().uuidString
        try fs.createDirectory(at: store.root.appending(path: name), withIntermediateDirectories: true)
        try Data(name.utf8).write(to: base.appending(path: "fixture-name"))
        let parent = LibraryEntry(name: name, parentID: "", path: name, kind: .folder)
        parent.id = "migration-root"
        context.insert(parent)
        for index in 0..<185 {
            let filename = String(format: "%03d.pdf", index)
            let item = LibraryEntry(name: filename, parentID: parent.id, path: name + "/" + filename, kind: .pdf, series: true)
            item.id = String(format: "migration-%03d", index)
            item.order = item.id
            try Data("fixture \(index)".utf8).write(to: store.diskURL(item.relativePath))
            if index < 180 {
                item.lastRead = Date(timeIntervalSince1970: Double(1000 + index % 3))
                item.readingData = try JSONEncoder().encode(ReadingRecord(key: "7", page: 7, fraction: 0.3, style: .vertical))
                item.bookmarkData = try JSONEncoder().encode([ReaderBookmark(id: "mark-7", pageKey: "7", pageNumber: 7, date: .now)])
            }
            context.insert(item)
        }
        try context.save()
        print("PASS: previous 0.1.6 schema seeded on disk with 185 books and 180 reading records")
        #else
        let name = String(decoding: try Data(contentsOf: base.appending(path: "fixture-name")), as: UTF8.self)
        defer { try? fs.removeItem(at: store.root.appending(path: name)) }
        func require(_ value: Bool, _ message: String) throws { if !value { throw ComicError.remote(message) } }
        func shelf(_ removed: Bool) throws -> [LibraryEntry] {
            var cursor: String?, items: [LibraryEntry] = []
            repeat {
                let page = try store.shelf(after: cursor, includingRemoved: removed)
                try require(page.items.count <= 36, "Shelf source page exceeded limit")
                items += page.items; cursor = page.next
            } while cursor != nil
            return items
        }
        func history() throws -> [LibraryEntry] {
            var cursor: HistoryCursor?, items: [LibraryEntry] = []
            repeat {
                let page = try store.history(after: cursor)
                try require(page.items.count <= 40, "History source page exceeded limit")
                items += page.items; cursor = page.next
            } while cursor != nil
            return items
        }
        guard let item = try store.entry("migration-000") else { throw ComicError.missingFile }
        try require(!item.shelfHidden && item.reading.page == 7 && item.bookmarks.first?.pageKey == "7", "Migration lost old data")
        let original = try Data(contentsOf: store.diskURL(item.relativePath))
        try require(try shelf(false).count == 186, "Migrated shelf count")
        try store.setShelfVisible(item, visible: false)
        try require(try shelf(false).count == 185 && shelf(true).count == 186, "Remove changed wrong scope")
        let reopened = try LibraryStore(container: container)
        try require(try reopened.entry(item.id)?.shelfHidden == true, "Shelf removal did not persist")
        try store.setShelfVisible(item, visible: true)
        let records = try history()
        try require(records.count == 180 && Set(records.map(\.id)).count == 180, "Cursor skipped equal timestamps")
        let beforeClear = try store.readingBackup()
        try store.saveBookmark(item, page: 7, key: "7", note: "keep this note")
        try store.updateProgress(item, record: ReadingRecord(key: "005.jpg", page: 4, fraction: 0.53, style: .vertical))
        try store.clearHistory(item)
        func checkReset(_ value: LibraryEntry) throws {
            try require(value.readingData.isEmpty && value.lastRead == .distantPast && value.reading.key.isEmpty &&
                        value.reading.page == 0 && value.reading.fraction == 0, "Stored position survived history reset")
        }
        try checkReset(item)
        try require(try item.bookmarks.first?.note == "keep this note" && history().count == 179, "Single reset crossed chapter boundary")
        guard let legacy = try store.entry("migration-179") else { throw ComicError.missingFile }
        // Simulate a previous release clearing the date but retaining page 5.
        legacy.lastRead = .distantPast
        legacy.readingData = try JSONEncoder().encode(ReadingRecord(key: "005.jpg", page: 4, fraction: 0.7))
        try store.setShelfVisible(legacy, visible: false)
        try require(try history().count == 178, "Hidden record fixture still visible")
        try require(try store.clearAllHistory() == 179, "Batch clear skipped hidden or later-page progress")
        try require(try history().isEmpty && store.clearAllHistory() == 0, "Clear must be idempotent")
        let fresh = try LibraryStore(container: container)
        for id in ["migration-000", "migration-099", "migration-100", "migration-179"] {
            guard let chapter = try fresh.entry(id) else { throw ComicError.missingFile }
            try checkReset(chapter)
            try require(try chapter.bookmarks.count == 1 && fresh.shelfResume(chapter) == nil, "Bookmark lost or stale resume")
        }
        try require(try fresh.entry(item.id)?.bookmarks.first?.note == "keep this note", "Reset lost note")
        try store.setShelfVisible(legacy, visible: true)
        let backup = try store.readingBackup()
        item.bookmarkData = Data()
        let restored = try store.restoreReadingBackup(backup)
        try require(restored.restored == 180 && item.bookmarks.first?.note == "keep this note", "Bookmark-only backup failed")
        try checkReset(item)
        _ = try store.restoreReadingBackup(beforeClear)
        try require(item.reading.page == 7 && item.bookmarks.first?.note == "keep this note", "Explicit progress restore failed")
        _ = try store.clearAllHistory()
        try require(try Data(contentsOf: store.diskURL(item.relativePath)) == original, "Source file modified")
        try store.updateProgress(item, record: item.reading)
        try require(try history().count == 1 && shelf(false).count == 186, "Rereading/readding failed")
        print("PASS: 0.1.6 persisted schema migration; paginated shelf/history with equal timestamps; remove/readd; single/all clear over 100; progress/bookmark backup/restore; source bytes unchanged")
        // Only UUID-named online-PDF directories may be removed. Never follow
        // symlinks into protected files, or remove unrelated temporary data.
        let temporary = base.appending(path: "storage-tmp")
        let online = temporary.appending(path: "OnlinePDF-" + UUID().uuidString)
        let unrelated = temporary.appending(path: "import-in-progress")
        for folder in [online, unrelated] { try fs.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data(repeating: 4, count: 16384).write(to: online.appending(path: "page.pdf"))
        try Data(repeating: 7, count: 16384).write(to: unrelated.appending(path: "keep.pdf"))
        try fs.createSymbolicLink(at: temporary.appending(path: "OnlinePDF-" + UUID().uuidString), withDestinationURL: unrelated)
        let beforeCleanup = try AppStorageUsage.bytes(at: temporary)
        try AppStorageUsage.clearOnlineFiles(in: temporary)
        try require(!fs.fileExists(atPath: online.path) && fs.fileExists(atPath: unrelated.appending(path: "keep.pdf").path), "Cache cleanup crossed its ownership boundary")
        try require(try AppStorageUsage.bytes(at: temporary) < beforeCleanup && Data(contentsOf: store.diskURL(item.relativePath)) == original,
                    "Cache accounting/cleanup changed the comic")
        print("PASS: streamed disk-size accounting and online cache cleanup preserve comics, unrelated files and symlink targets")
        // Simulate an iOS container with an unreadable root SystemData, and
        // another protected directory inside an explicitly owned data root.
        let accounting = base.appending(path: "accounting")
        let dataRoot = accounting.appending(path: "AppData")
        let bundle = accounting.appending(path: "Reader.app")
        let documents = dataRoot.appending(path: "Documents")
        let cache = dataRoot.appending(path: "Library/Caches/MangaReader")
        let appSupport = dataRoot.appending(path: "Library/Application Support")
        let protected = dataRoot.appending(path: "SystemData")
        let denied = documents.appending(path: "protected-file")
        let unknown = dataRoot.appending(path: "Library/SystemPrivate")
        for folder in [bundle, documents, cache, appSupport, protected, denied, unknown] {
            try fs.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data(repeating: 1, count: 16384).write(to: documents.appending(path: "owned.pdf"))
        try Data(repeating: 2, count: 16384).write(to: cache.appending(path: "owned.png"))
        try Data(repeating: 3, count: 1_048_576).write(to: unknown.appending(path: "must-not-count"))
        try Data(repeating: 4, count: 16384).write(to: denied.appending(path: "unreadable"))
        try fs.setAttributes([.posixPermissions: 0o000], ofItemAtPath: protected.path)
        try fs.setAttributes([.posixPermissions: 0o000], ofItemAtPath: denied.path)
        defer {
            try? fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: protected.path)
            try? fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path)
        }
        let usage = try AppStorageUsage.scan(dataRoot: dataRoot, bundle: bundle, library: documents,
            offline: nil, cache: cache, temporary: temporary, ownedData: [])
        try require(usage.partial && usage.comics > 0 && usage.images > 0 && usage.total < 1_048_576,
                    "Protected folders or unrelated system data broke app-only storage accounting")
        try AppStorageUsage.clearOnlineFiles(in: temporary)
        try require(fs.fileExists(atPath: documents.appending(path: "owned.pdf").path), "Storage cleanup deleted the comic")
        print("PASS: app-only storage skips root SystemData and unrelated Library data; unreadable owned subfolder is reported as partial; cache cleanup remains available")
        // Reproduce an interrupted deletion before its database transaction.
        let support = try fs.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let deletion = support.appending(path: "StorageDeletion")
        let operation = UUID()
        let staged = deletion.appending(path: operation.uuidString)
        try fs.createDirectory(at: staged, withIntermediateDirectories: true)
        let originalPath = item.relativePath
        try fs.moveItem(at: store.diskURL(originalPath), to: staged.appending(path: "0"))
        let journal: [String: Any] = ["operation": operation.uuidString, "targets": [["id": item.id, "path": originalPath]]]
        try JSONSerialization.data(withJSONObject: journal).write(to: deletion.appending(path: "pending.json"), options: .atomic)
        _ = try LibraryStore(container: container)
        try require(try Data(contentsOf: store.diskURL(originalPath)) == original, "Interrupted deletion was not recovered")
        try store.deleteLocalFiles(["migration-root"])
        try require(try store.entry("migration-root") == nil && store.entry("migration-000") == nil &&
                    !fs.fileExists(atPath: store.root.appending(path: name).path), "Explicit deletion did not cover the full paged subtree")
        print("PASS: interrupted deletion restores original bytes; explicit storage deletion removes a 185-book subtree and its metadata")
        #endif
    }
}
