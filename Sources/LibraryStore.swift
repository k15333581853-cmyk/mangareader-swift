import Foundation
import CryptoKit
import Observation
import SwiftData
import UniformTypeIdentifiers

@Model
final class LibraryEntry {
    @Attribute(.unique) var id: String
    var parentID: String
    var name: String
    var order: String
    var relativePath: String
    var kindValue: String
    var remoteKey: String
    var pinOrder: Int = 0
    var shelfTags: String = ""
    var shelfIntro: String = ""
    @Attribute(.externalStorage) var customCover: Data?
    var shelfAuthor: String = ""
    var series: Bool
    var shelfHidden: Bool = false
    var addedAt: Date
    var lastRead: Date
    var readingData: Data
    var bookmarkData: Data
    var version: String

    init(name: String, parentID: String, path: String, kind: ComicKind, series: Bool = false) {
        let id = UUID().uuidString
        self.id = id
        self.name = name
        self.parentID = parentID
        relativePath = path
        kindValue = kind.rawValue
        self.series = series
        order = naturalKey(name) + "/" + id
        remoteKey = ""
        addedAt = .now
        lastRead = .distantPast
        readingData = Data()
        bookmarkData = Data()
        version = UUID().uuidString
    }

    var kind: ComicKind { ComicKind(rawValue: kindValue) ?? .folder }
    var displayName: String { chapterDisplayName(name) }
    // The image index stores a synthetic child called 本目录图片.
    var readerName: String { kind == .images ? (relativePath as NSString).lastPathComponent : displayName }
    var reading: ReadingRecord { (try? JSONDecoder().decode(ReadingRecord.self, from: readingData)) ?? .init() }
    var bookmarks: [ReaderBookmark] { (try? JSONDecoder().decode([ReaderBookmark].self, from: bookmarkData)) ?? [] }
}

struct IndexedItem: Sendable {
    let name: String
    let kind: ComicKind
    let children: [IndexedItem]

    var containsComic: Bool {
        kind != .folder || children.contains(where: \.containsComic)
    }
}

struct LibraryPage {
    let items: [LibraryEntry]
    let next: String?
}

struct LibraryChapterBatch {
    static let size = 12
    let total: Int
    let page: Int
    let items: [LibraryEntry]
    let currentID: String?
    let hasFolders: Bool
    var imageChapters: [String: LibraryEntry] = [:]
    var pageCount: Int { max(1, (total + Self.size - 1) / Self.size) }
    var next: Int? { page + 1 < pageCount ? page + 1 : nil }
}

struct HistoryCursor {
    let date: Date
    let id: String
}

struct HistoryPage {
    let items: [LibraryEntry]
    let next: HistoryCursor?
}

private struct DiskChange: Codable {
    let id: String
    let old: String
    let new: String
    let parent: String
    let name: String
}

private struct DiskDeletion: Codable {
    struct Target: Codable { let id: String; let path: String }
    let operation: UUID
    let targets: [Target]
}

private struct DiskImport: Codable {
    let parent: String
    let path: String
    let remoteKey: String
}

private struct ReadingBackup: Codable {
    let version: Int
    let items: [Item]

    struct Item: Codable {
        let path: String
        let kind: ComicKind
        let fingerprint: String
        let record: ReadingRecord
        let bookmarks: [ReaderBookmark]
        let lastRead: Date
    }
}

@Observable @MainActor
final class LibraryStore {
    nonisolated static let rootID = ""
    private static let pageSize = 36
    let root: URL
    let documents: URL
    let cache: URL
    let storageDataURLs: [URL]
    private let staging: URL
    private let journal: URL
    private let importJournal: URL
    private let deletionStorage: URL
    private let context: ModelContext
    private let files = FileManager.default

    private(set) var revision = 0
    private(set) var importing = false
    @ObservationIgnored private var refreshingFiles = false
    @ObservationIgnored private var waitingForRefresh: [CheckedContinuation<Void, Never>] = []
    var failure: String?
    @ObservationIgnored var onBookmarkChange: ((ChapterReference, [ReaderBookmark]) -> Void)?

    init(container: ModelContainer, documentsDirectory: URL? = nil) throws {
        context = ModelContext(container)
        context.autosaveEnabled = false
        documents = try documentsDirectory ?? files.url(for: .documentDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
        let caches = try files.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        root = documents.appending(path: "漫画", directoryHint: .isDirectory)
        staging = support.appending(path: "Import", directoryHint: .isDirectory)
        cache = caches.appending(path: "MangaReader", directoryHint: .isDirectory)
        journal = support.appending(path: "DirectoryMove.json")
        importJournal = support.appending(path: "DirectoryImport.json")
        deletionStorage = support.appending(path: "StorageDeletion", directoryHint: .isDirectory)
        let preferences = try files.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Preferences").appending(path: (Bundle.main.bundleIdentifier ?? "io.mangareader.library") + ".plist")
        let database = container.configurations.first?.url
        let statistics = support.appending(path: "ReadingStatistics.sqlite")
        let databases = [statistics] + (database.map { [$0] } ?? [])
        storageDataURLs = [staging, journal, importJournal, deletionStorage, preferences, support.appending(path: "Books"),
                           support.appending(path: "DownloadInbox")] + databases.flatMap {
            [$0, URL(fileURLWithPath: $0.path + "-wal"), URL(fileURLWithPath: $0.path + "-shm")]
        }
        for directory in [root, staging, cache, deletionStorage] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try recoverMove()
        try recoverImport()
        try recoverDeletion()
        try restoreUnindexedRoots()
    }

    /// Explicit storage-management deletion. Stage files on the same volume,
    /// commit metadata once, then remove staged bytes. A journal recovers crashes.
    func deleteLocalFiles(_ ids: [String]) throws {
        guard !importing else { throw ComicError.importBusy }
        guard !ids.isEmpty, ids.count <= 36, Set(ids).count == ids.count else {
            throw ComicError.remote("请每次选择当前页中的漫画。")
        }
        try recoverDeletion()
        let entries = try ids.map { id -> LibraryEntry in
            guard let item = try entry(id), !reference(item).isRemote, item.kind != .images else {
                throw ComicError.remote("请返回上一级管理这个图片目录。")
            }
            _ = try ownedLocalURL(item.relativePath)
            return item
        }
        guard Set(entries.map(\.parentID)).count == 1 else { throw ComicError.invalidMove }
        let operation = DiskDeletion(operation: UUID(), targets: entries.map { .init(id: $0.id, path: $0.relativePath) })
        let folder = deletionStorage.appending(path: operation.operation.uuidString)
        let journal = deletionStorage.appending(path: "pending.json")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(operation).write(to: journal, options: .atomic)
        var committed = false
        var removedMarks: [ChapterReference] = []
        do {
            for (index, item) in entries.enumerated() {
                let source = try ownedLocalURL(item.relativePath)
                if files.fileExists(atPath: source.path) { try files.moveItem(at: source, to: folder.appending(path: String(index))) }
                try deleteMetadata(item, depth: 0, removedMarks: &removedMarks)
            }
            try save(refresh: true)
            committed = true
            for chapter in removedMarks {
                if !chapter.remoteKey.isEmpty,
                   let online = try? remoteEntry("online|" + chapter.remoteKey) {
                    onBookmarkChange?(reference(online), online.bookmarks)
                } else {
                    onBookmarkChange?(chapter, [])
                }
            }
            try recoverDeletion()
        } catch {
            if !committed { context.rollback(); try? recoverDeletion() }
            throw error
        }
    }

    private func ownedLocalURL(_ path: String) throws -> URL {
        let url = diskURL(path).standardizedFileURL
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard url.resolvingSymlinksInPath().path.hasPrefix(base) else { throw ComicError.invalidMove }
        return url
    }

    private func deleteMetadata(_ item: LibraryEntry, depth: Int, removedMarks: inout [ChapterReference]) throws {
        guard depth < 24 else { throw ComicError.directoryTooDeep }
        var cursor: String?
        repeat {
            let page = try children(item.id, after: cursor)
            for child in page.items { try deleteMetadata(child, depth: depth + 1, removedMarks: &removedMarks) }
            cursor = page.next
        } while cursor != nil
        if onBookmarkChange != nil && item.kind != .folder && !item.bookmarkData.isEmpty {
            removedMarks.append(reference(item))
        }
        context.delete(item)
    }

    private func recoverDeletion() throws {
        let journal = deletionStorage.appending(path: "pending.json")
        guard files.fileExists(atPath: journal.path) else { return }
        let pending = try JSONDecoder().decode(DiskDeletion.self, from: Data(contentsOf: journal))
        let folder = deletionStorage.appending(path: pending.operation.uuidString)
        let existing = try pending.targets.filter { try entry($0.id) != nil }
        guard existing.isEmpty || existing.count == pending.targets.count else {
            throw ComicError.remote("删除记录需要核对，原文件已保留。")
        }
        if !existing.isEmpty {
            for (index, item) in pending.targets.enumerated() {
                let staged = folder.appending(path: String(index))
                let destination = try ownedLocalURL(item.path)
                if files.fileExists(atPath: staged.path) {
                    guard !files.fileExists(atPath: destination.path) else { throw ComicError.duplicateName }
                    try files.moveItem(at: staged, to: destination)
                }
            }
        }
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
        try files.removeItem(at: journal)
    }

    func entry(_ id: String) throws -> LibraryEntry? {
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.id == id })
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    func comicGroups(after: String?) throws -> LibraryPage {
        let lower = after ?? "", kind = ComicKind.folder.rawValue
        return try fetchPage(#Predicate { $0.parentID == "" && $0.kindValue == kind && $0.order > lower })
    }

    // Leave synthetic image entries and the shared WebDAV container out of the picker.
    // Empty search shows shelf roots and individual downloads. A title search also
    // reaches works nested in ordinary, unmarked collection folders.
    func danmakuTargets(query: String, after: String?) throws -> LibraryPage {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = after ?? "", folder = ComicKind.folder.rawValue, archive = ComicKind.archive.rawValue
        let shared = "folder|webdav-offline"
        if term.isEmpty {
            let offline = try remoteEntry(shared)?.id ?? "no-offline-folder"
            return try fetchPage(#Predicate<LibraryEntry> {
                $0.order > lower && ($0.kindValue == folder || $0.kindValue == archive) &&
                $0.remoteKey != shared && ($0.parentID == "" || $0.series || $0.parentID == offline)
            })
        }
        return try fetchPage(#Predicate<LibraryEntry> {
            $0.order > lower && ($0.kindValue == folder || $0.kindValue == archive) &&
            $0.remoteKey != shared && $0.parentID != "online-history" && $0.name.contains(term)
        })
    }

    // Resolve once per chapter, including preloaded chapters in the strip. A child
    // work, even if unbound, must not inherit comments from a parent collection.
    func danmakuCandidates(for chapter: LibraryEntry) throws -> [UUID] {
        guard chapter.kind != .pdf, chapter.parentID != "online-history" else { return [] }
        var candidates = [UUID]()
        var current = chapter
        for _ in 0...24 {
            guard current.remoteKey != "folder|webdav-offline" else { break }
            if current.kind == .folder || current.kind == .archive {
                guard let id = UUID(uuidString: current.id) else { return [] }
                candidates.append(id)
            }
            if current.series || current.parentID.isEmpty || current.remoteKey.hasPrefix("folder|") { break }
            guard let parent = try entry(current.parentID), parent.kind == .folder else { break }
            current = parent
        }
        return candidates
    }

    func groupCount(_ parent: String) throws -> Int {
        try context.fetchCount(FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.parentID == parent }))
    }

    func children(_ parent: String, after: String? = nil) throws -> LibraryPage {
        let lowerBound = after ?? ""
        let batch = try fetchPage(#Predicate { $0.parentID == parent && $0.order > lowerBound })
        return batch
    }

    func storageItems(_ parent: String, after: String? = nil, excludingID: String? = nil) throws -> LibraryPage {
        let lower = after ?? "", excluded = excludingID ?? ""
        return try fetchPage(#Predicate { $0.parentID == parent && $0.order > lower && $0.id != excluded })
    }

    func shelf(after: String? = nil, includingRemoved: Bool = false) throws -> LibraryPage {
        let lowerBound = after ?? ""
        return try fetchPage(#Predicate {
            ($0.parentID == "" || $0.series) && (includingRemoved || !$0.shelfHidden) && $0.order > lowerBound
        })
    }

    func updateShelfMetadata() throws { try save(refresh: true) }

    /// A pinned group sorts first in both directions. Each key ends with the unique entry ID.
    func shelfResults(after: String?, query: String, descending: Bool) throws -> LibraryPage {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let unfiltered = term.isEmpty
        // At most two bounded reads. Visit pinned titles before ordinary
        // titles and use the remaining capacity when crossing the boundary.
        let previousPin = after?.first == "n" ? 0 : -1
        let cursor = String((after ?? "").dropFirst())
        let order: SortOrder = descending ? .reverse : .forward
        var rows: [LibraryEntry] = []
        for pin in previousPin...0 {
            let pivot = pin == previousPin ? cursor : ""
            let predicate: Predicate<LibraryEntry>
            if pivot.isEmpty {
                predicate = #Predicate<LibraryEntry> {
                    ($0.parentID == "" || $0.series) && !$0.shelfHidden && $0.pinOrder == pin &&
                    (unfiltered || $0.name.contains(term) || $0.shelfTags.contains(term))
                }
            } else if descending {
                predicate = #Predicate<LibraryEntry> {
                    ($0.parentID == "" || $0.series) && !$0.shelfHidden &&
                    $0.pinOrder == pin && $0.order < pivot &&
                    (unfiltered || $0.name.contains(term) || $0.shelfTags.contains(term))
                }
            } else {
                predicate = #Predicate<LibraryEntry> {
                    ($0.parentID == "" || $0.series) && !$0.shelfHidden &&
                    $0.pinOrder == pin && $0.order > pivot &&
                    (unfiltered || $0.name.contains(term) || $0.shelfTags.contains(term))
                }
            }
            var request = FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\LibraryEntry.order, order: order)])
            request.fetchLimit = Self.pageSize + 1 - rows.count
            rows.append(contentsOf: try context.fetch(request))
            if rows.count > Self.pageSize { break }
        }
        let items = Array(rows.prefix(Self.pageSize))
        let next = rows.count > Self.pageSize ? items.last.map { ($0.pinOrder < 0 ? "p" : "n") + $0.order } : nil
        return LibraryPage(items: items, next: next)
    }

    /// Resolve a chapter through its actual ancestors. A marked nested series
    /// overrides its container. The shared offline root is not a single title.
    func shelfSeries(_ chapter: LibraryEntry) throws -> LibraryEntry {
        var item = chapter
        for _ in 0..<24 {
            if item.series || item.parentID.isEmpty || item.parentID == "online-history" ||
                item.remoteKey.hasPrefix("folder|") { break }
            guard let parent = try entry(item.parentID), parent.kind == .folder,
                  parent.remoteKey != "folder|webdav-offline" else { break }
            item = parent
        }
        return item
    }

    /// Use the same source and directory identity for online and downloaded chapters.
    func remoteSeries(_ chapter: LibraryEntry) -> (key: String, title: String)? {
        guard !chapter.remoteKey.isEmpty, chapter.kind != .folder else { return nil }
        let fields = reference(chapter).remoteKey.split(separator: "|", maxSplits: 1)
        guard fields.count == 2, UUID(uuidString: String(fields[0])) != nil,
              let url = URL(string: String(fields[1])) else { return nil }
        let parent = chapter.kind == .images ? url : url.deletingLastPathComponent()
        guard !parent.lastPathComponent.isEmpty, parent.lastPathComponent != "/" else { return nil }
        return (String(fields[0]) + "|" + parent.absoluteString, parent.lastPathComponent)
    }

    func resumeTitle(_ chapter: LibraryEntry) throws -> String {
        if let source = remoteSeries(chapter) { return source.title }
        return try shelfSeries(chapter).displayName
    }

    func shelfResume(_ item: LibraryEntry) throws -> LibraryEntry? {
        if item.kind != .folder {
            return item.readingData.isEmpty && item.lastRead == .distantPast ? nil : item
        }
        let path = item.relativePath, prefix = path + "/"
        let folder = ComicKind.folder.rawValue, cutoff = Date.distantPast
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate {
            $0.kindValue != folder && $0.lastRead > cutoff &&
            ($0.relativePath == path || $0.relativePath.starts(with: prefix))
        }, sortBy: [SortDescriptor(\LibraryEntry.lastRead, order: .reverse), SortDescriptor(\LibraryEntry.id)])
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    func chapterCount(_ folder: LibraryEntry) throws -> Int {
        if folder.kind != .folder { return 1 }
        let parent = folder.id
        return try context.fetchCount(FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.parentID == parent }))
    }

    func containsSubfolders(_ folder: LibraryEntry) throws -> Bool {
        guard folder.kind == .folder else { return false }
        let parent = folder.id, kind = ComicKind.folder.rawValue
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.parentID == parent && $0.kindValue == kind })
        request.fetchLimit = 1
        return try !context.fetch(request).isEmpty
    }

    /// Random access to a fixed-size range. Use a source-side rank to jump
    /// directly to the current chapter even when it is many pages away.
    func chapterBatch(in book: LibraryEntry, page requested: Int?, descending: Bool,
                      resume: LibraryEntry?) throws -> LibraryChapterBatch {
        if book.kind != .folder {
            return LibraryChapterBatch(total: 1, page: 0, items: [book], currentID: resume?.id, hasFolders: false)
        }
        let parent = book.id
        let total = try chapterCount(book)
        var current = resume
        for _ in 0..<24 {
            guard let child = current, child.parentID != parent else { break }
            current = try entry(child.parentID)
        }
        if current?.parentID != parent { current = nil }
        var page = requested ?? 0
        if requested == nil, let current {
            let pivot = current.order
            let rank = try context.fetchCount(FetchDescriptor<LibraryEntry>(predicate: #Predicate {
                $0.parentID == parent && $0.order < pivot
            }))
            page = (descending ? total - rank - 1 : rank) / LibraryChapterBatch.size
        }
        page = min(max(0, page), max(0, total - 1) / LibraryChapterBatch.size)
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.parentID == parent },
            sortBy: [SortDescriptor(\LibraryEntry.order, order: descending ? .reverse : .forward)])
        request.fetchLimit = LibraryChapterBatch.size
        request.fetchOffset = page * LibraryChapterBatch.size
        let items = try context.fetch(request)
        var result = LibraryChapterBatch(total: total, page: page, items: items,
                                         currentID: current?.id, hasFolders: try containsSubfolders(book))
        // At most twelve current-page folders. A mixed directory still opens
        // as its own detail page so that none of its children are hidden.
        for item in items where item.kind == .folder && !item.series {
            if let images = try singleImageChapter(in: item) { result.imageChapters[item.id] = images }
        }
        return result
    }

    private func singleImageChapter(in folder: LibraryEntry) throws -> LibraryEntry? {
        let parent = folder.id
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.parentID == parent },
                                                     sortBy: [SortDescriptor(\LibraryEntry.order)])
        request.fetchLimit = 2 // existence / uniqueness check only
        let children = try context.fetch(request)
        guard children.count == 1, let item = children.first, item.kind == .images else { return nil }
        return item
    }

    func hasShelfEntries() throws -> Bool {
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.parentID == "" || $0.series })
        request.fetchLimit = 1
        return try !context.fetch(request).isEmpty
    }

    func setShelfVisible(_ entry: LibraryEntry, visible: Bool) throws {
        entry.shelfHidden = !visible
        try save(refresh: true)
    }

    private func fetchPage(_ predicate: Predicate<LibraryEntry>, descending: Bool = false) throws -> LibraryPage {
        var request = FetchDescriptor(predicate: predicate,
                                      sortBy: [SortDescriptor(\LibraryEntry.order, order: descending ? .reverse : .forward)])
        request.fetchLimit = Self.pageSize + 1
        let result = try context.fetch(request)
        let items = Array(result.prefix(Self.pageSize))
        return LibraryPage(items: items, next: result.count > Self.pageSize ? items.last?.order : nil)
    }

    // Stable UUID cursor for a bounded, one-time statistics index backfill.
    func statisticsEntries(after: String?) throws -> LibraryPage {
        let lowerBound = after ?? ""
        let folder = ComicKind.folder.rawValue
        var request = FetchDescriptor<LibraryEntry>(
            predicate: #Predicate { $0.id > lowerBound && $0.kindValue != folder },
            sortBy: [SortDescriptor(\LibraryEntry.id)])
        request.fetchLimit = Self.pageSize + 1
        let entries = try context.fetch(request)
        let page = Array(entries.prefix(Self.pageSize))
        return LibraryPage(items: page, next: entries.count > Self.pageSize ? page.last?.id : nil)
    }

    func recent() throws -> [LibraryEntry] {
        let cutoff = Date.distantPast
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.lastRead > cutoff && $0.parentID != "online-history" },
            sortBy: [SortDescriptor(\LibraryEntry.lastRead, order: .reverse), SortDescriptor(\LibraryEntry.id)])
        request.fetchLimit = 8
        return try context.fetch(request)
    }

    /// Forty records per source page, ordered by timestamp plus a unique ID.
    func history(after: HistoryCursor? = nil) throws -> HistoryPage {
        let cutoff = Date.distantPast
        let before = after?.date ?? Date.distantFuture
        let lastID = after?.id ?? ""
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate {
            $0.lastRead > cutoff && ($0.lastRead < before || ($0.lastRead == before && $0.id > lastID))
        }, sortBy: [SortDescriptor(\LibraryEntry.lastRead, order: .reverse), SortDescriptor(\LibraryEntry.id)])
        request.fetchLimit = 41
        let result = try context.fetch(request)
        let items = Array(result.prefix(40))
        let next = result.count > 40 ? items.last.map { HistoryCursor(date: $0.lastRead, id: $0.id) } : nil
        return HistoryPage(items: items, next: next)
    }

    private func resetReadingPosition(_ entry: LibraryEntry) {
        entry.lastRead = .distantPast
        entry.readingData = Data()
    }

    func clearHistory(_ entry: LibraryEntry) throws {
        resetReadingPosition(entry)
        try save(refresh: true)
    }

    @discardableResult
    func clearAllHistory() throws -> Int {
        var after = ""
        var count = 0
        defer { if count > 0 { refreshShelf() } }
        // Old versions hid rows by resetting only lastRead. Scan by stable ID,
        // including those rows, and leave untouched entries out of each save.
        while true {
            let lowerBound = after
            var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate {
                $0.id > lowerBound
            }, sortBy: [SortDescriptor(\LibraryEntry.id)])
            request.fetchLimit = 100
            let batch = try context.fetch(request)
            guard let last = batch.last else { break }
            after = last.id
            var changed = 0
            for entry in batch where entry.lastRead > .distantPast || !entry.readingData.isEmpty {
                resetReadingPosition(entry)
                changed += 1
            }
            if changed > 0 {
                try save()
                count += changed
            }
            if batch.count < 100 { break }
        }
        return count
    }

    func remoteEntry(_ key: String) throws -> LibraryEntry? {
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.remoteKey == key })
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    func reference(_ entry: LibraryEntry) -> ChapterReference {
        ChapterReference(id: entry.id, name: entry.readerName, url: entry.remoteKey.hasPrefix("online|")
                         ? (URL(string: entry.relativePath) ?? diskURL(entry.relativePath)) : diskURL(entry.relativePath),
                         kind: entry.kind, version: entry.version, parentID: entry.parentID,
                         remoteKey: entry.remoteKey.hasPrefix("online|") ? String(entry.remoteKey.dropFirst(7)) : entry.remoteKey)
    }

    #if !os(iOS)
    /// Online history is metadata only. It lives outside the local-file tree,
    /// and never stores a credential or masquerades as an offline chapter.
    func onlinePDF(_ item: DAVItem, source: DAVSource) throws -> LibraryEntry {
        let key = "online|" + source.key(item.url)
        if let existing = try remoteEntry(key) { return existing }
        guard ComicKind.file(item.name) == .pdf, DAVAddress.permits(item.url, under: source.root) else {
            throw ComicError.remote("这个文件无法在线打开。")
        }
        let entry = LibraryEntry(name: item.name, parentID: "online-history", path: item.url.absoluteString, kind: .pdf)
        entry.remoteKey = key
        context.insert(entry)
        try save(refresh: true)
        return entry
    }

    #endif

    /// Keep bookmark identity and existing notes on a conflict. An old plain
    /// bookmark may still receive a note from backup or its online copy.
    private func mergedBookmarks(_ existing: [ReaderBookmark], adding incoming: [ReaderBookmark]) -> [ReaderBookmark] {
        var marks = Dictionary(existing.map { ($0.pageKey, $0) }, uniquingKeysWith: { first, _ in first })
        for mark in incoming {
            guard var kept = marks[mark.pageKey] else { marks[mark.pageKey] = mark; continue }
            guard kept.note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
                  let note = mark.note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            kept.note = note
            kept.noteCreatedAt = mark.noteCreatedAt ?? mark.date
            marks[mark.pageKey] = kept
        }
        return marks.values.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }

    func adoptOnlineHistory(into local: LibraryEntry) throws {
        guard !local.remoteKey.isEmpty, let online = try remoteEntry("online|" + local.remoteKey) else { return }
        if online.lastRead > local.lastRead {
            local.readingData = online.readingData
            local.lastRead = online.lastRead
        }
        let marks = mergedBookmarks(local.bookmarks, adding: online.bookmarks)
        local.bookmarkData = try JSONEncoder().encode(marks)
        online.lastRead = .distantPast // continue-reading now uses the offline copy
        try save(refresh: true)
        onBookmarkChange?(reference(local), local.bookmarks)
    }

    func firstChapter(in item: LibraryEntry, depth: Int = 0) throws -> LibraryEntry? {
        try edgeChapter(in: item, depth: depth, backwards: false)
    }

    // Seek directly to the preceding sibling or the last page of a volume.
    // The natural order key includes the UUID, even for duplicate names.
    private func chapterSiblings(_ parent: String, cursor: String?, backwards: Bool) throws -> LibraryPage {
        guard backwards else { return try children(parent, after: cursor) }
        guard let cursor else {
            return try fetchPage(#Predicate { $0.parentID == parent }, descending: true)
        }
        return try fetchPage(#Predicate { $0.parentID == parent && $0.order < cursor }, descending: true)
    }

    private func edgeChapter(in item: LibraryEntry, depth: Int, backwards: Bool) throws -> LibraryEntry? {
        guard depth < 24 else { return nil }
        if item.kind != .folder { return item }
        var next: String?
        var extra: LibraryEntry?
        repeat {
            let page = try chapterSiblings(item.id, cursor: next, backwards: backwards)
            for child in page.items {
                // A leading 特别篇 can sort ahead of 第001话. Prefer the main
                // story when opening a whole work, but keep extra-only books.
                if ShelfChapterName(child.name).group == .extra {
                    if extra == nil { extra = try edgeChapter(in: child, depth: depth + 1, backwards: backwards) }
                    continue
                }
                if let chapter = try edgeChapter(in: child, depth: depth + 1, backwards: backwards) { return chapter }
            }
            next = page.next
        } while next != nil
        return extra
    }

    // Show sibling image chapters instead of the synthetic one-row directory.
    func contentsFolder(for current: LibraryEntry) throws -> LibraryEntry {
        guard !current.parentID.isEmpty, !current.series,
              let parent = try entry(current.parentID) else { return current }
        if current.kind == .images, !parent.parentID.isEmpty, !parent.series,
           !parent.remoteKey.hasPrefix("folder|"), try singleImageChapter(in: parent)?.id == current.id,
           let outer = try entry(parent.parentID), outer.remoteKey != "folder|webdav-offline" { return outer }
        return parent
    }

    func volumeParent(of folder: LibraryEntry) throws -> LibraryEntry? {
        guard folder.kind == .folder, !folder.series, !folder.parentID.isEmpty,
              !folder.remoteKey.hasPrefix("folder|"), ShelfChapterName(folder.name).group != nil,
              let parent = try entry(folder.parentID), parent.remoteKey != "folder|webdav-offline" else { return nil }
        return parent
    }

    func nextChapter(after chapter: ChapterReference) throws -> LibraryEntry? {
        try adjacentChapter(to: chapter, backwards: false)
    }

    func previousChapter(before chapter: ChapterReference) throws -> LibraryEntry? {
        try adjacentChapter(to: chapter, backwards: true)
    }

    private func adjacentChapter(to chapter: ChapterReference, backwards: Bool) throws -> LibraryEntry? {
        // Root files and online-history placeholders have no local sibling series.
        guard let current = try entry(chapter.id), !current.parentID.isEmpty,
              current.parentID != "online-history", !current.series else { return nil }
        return try neighbor(of: current, depth: 0, backwards: backwards)
    }

    private func neighbor(of current: LibraryEntry, depth: Int, backwards: Bool) throws -> LibraryEntry? {
        guard depth < 24, !current.parentID.isEmpty, !current.series,
              !current.remoteKey.hasPrefix("folder|") else { return nil }
        let currentName = ShelfChapterName(current.name)
        var next: String? = current.order
        repeat {
            let page = try chapterSiblings(current.parentID, cursor: next, backwards: backwards)
            for candidate in page.items {
                // Never turn into another explicitly marked work, including a
                // separate WebDAV folder under the shared offline container.
                guard !candidate.series, !candidate.remoteKey.hasPrefix("folder|") else { return nil }
                let candidateName = ShelfChapterName(candidate.name)
                if candidateName.group == .extra && currentName.group != .extra { continue }
                if currentName.group == .extra && candidateName.group != .extra { return nil }
                if current.kind == .folder, currentName.isVolume {
                    let ordered = backwards ? currentName.follows(candidateName) : candidateName.follows(currentName)
                    guard candidate.kind == .folder, ordered else { return nil }
                }
                if let readable = try edgeChapter(in: candidate, depth: 0, backwards: backwards) {
                    guard try shelfSeries(readable).id == shelfSeries(current).id else { return nil }
                    return readable
                }
            }
            next = page.next
        } while next != nil
        guard let folder = try entry(current.parentID), !folder.series,
              !folder.remoteKey.hasPrefix("folder|"), !folder.parentID.isEmpty else { return nil }
        let name = ShelfChapterName(folder.name)
        // Only climb recognized volumes or a single numbered image chapter.
        // Ordinary directories, side stories and separate series stop here.
        if name.isVolume { return try neighbor(of: folder, depth: depth + 1, backwards: backwards) }
        if current.kind == .images, name.number != nil,
           try singleImageChapter(in: folder)?.id == current.id {
            return try neighbor(of: folder, depth: depth + 1, backwards: backwards)
        }
        return nil
    }

    func setSeries(_ entry: LibraryEntry) throws {
        entry.series.toggle()
        if entry.series { entry.shelfHidden = false }
        try save(refresh: true)
    }

    func updateProgress(_ entry: LibraryEntry, record: ReadingRecord) throws {
        entry.readingData = try JSONEncoder().encode(record)
        entry.lastRead = .now
        try save()
    }

    func refreshShelf() { revision += 1 }

    func toggleBookmark(_ entry: LibraryEntry, page: Int, key: String) throws {
        var bookmarks = entry.bookmarks
        if let index = bookmarks.firstIndex(where: { $0.pageKey == key }) {
            bookmarks.remove(at: index)
        } else {
            bookmarks.append(ReaderBookmark(id: UUID().uuidString, pageKey: key, pageNumber: page, date: .now))
        }
        entry.bookmarkData = try JSONEncoder().encode(bookmarks)
        try save()
        onBookmarkChange?(reference(entry), bookmarks)
    }

    func saveBookmark(_ entry: LibraryEntry, page: Int, key: String, note: String) throws {
        var marks = entry.bookmarks
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = marks.firstIndex(where: { $0.pageKey == key }) {
            if text.isEmpty { marks[index].noteCreatedAt = nil }
            else if marks[index].note?.isEmpty != false { marks[index].noteCreatedAt = .now }
            marks[index].note = text.isEmpty ? nil : text
        } else {
            var mark = ReaderBookmark(id: UUID().uuidString, pageKey: key, pageNumber: page, date: .now)
            mark.note = text.isEmpty ? nil : text
            mark.noteCreatedAt = text.isEmpty ? nil : mark.date
            marks.append(mark)
        }
        entry.bookmarkData = try JSONEncoder().encode(marks)
        try save()
        onBookmarkChange?(reference(entry), marks)
    }

    func readingBackup() throws -> Data {
        var items: [ReadingBackup.Item] = []
        var after = ""
        let folder = ComicKind.folder.rawValue
        let cutoff = Date.distantPast
        while true {
            let lowerBound = after
            var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate {
                $0.id > lowerBound && $0.kindValue != folder
            }, sortBy: [SortDescriptor(\LibraryEntry.id)])
            request.fetchLimit = 80
            let batch = try context.fetch(request)
            guard let last = batch.last else { break }
            for item in batch {
                guard item.lastRead > cutoff || !item.readingData.isEmpty || !item.bookmarkData.isEmpty,
                      let fingerprint = try? contentFingerprint(item) else { continue }
                items.append(.init(path: item.relativePath, kind: item.kind, fingerprint: fingerprint,
                                   record: item.reading, bookmarks: item.bookmarks, lastRead: item.lastRead))
            }
            after = last.id
        }
        return try JSONEncoder().encode(ReadingBackup(version: 1, items: items))
    }

    func restoreReadingBackup(_ data: Data) throws -> (restored: Int, skipped: Int) {
        let snapshot = try JSONDecoder().decode(ReadingBackup.self, from: data)
        guard snapshot.version == 1 else { throw ComicError.remote("暂不支持此备份版本。") }
        var restored = 0
        var withNotes: [LibraryEntry] = []
        for backup in snapshot.items {
            let path = backup.path
            let kind = backup.kind.rawValue
            var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate {
                $0.relativePath == path && $0.kindValue == kind
            })
            request.fetchLimit = 2
            let candidates = try context.fetch(request)
            guard candidates.count == 1, let item = candidates.first,
                  (try? contentFingerprint(item)) == backup.fingerprint else { continue }
            if backup.lastRead > item.lastRead {
                item.readingData = try JSONEncoder().encode(backup.record)
                item.lastRead = backup.lastRead
            }
            let marks = mergedBookmarks(item.bookmarks, adding: backup.bookmarks)
            item.bookmarkData = try JSONEncoder().encode(marks)
            if marks.contains(where: { $0.note?.isEmpty == false }) { withNotes.append(item) }
            restored += 1
        }
        try save(refresh: true)
        for item in withNotes { onBookmarkChange?(reference(item), item.bookmarks) }
        return (restored, snapshot.items.count - restored)
    }

    private func contentFingerprint(_ entry: LibraryEntry) throws -> String {
        let url = diskURL(entry.relativePath)
        var hash = SHA256()
        if entry.kind == .images {
            guard let iterator = files.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { throw ComicError.missingFile }
            var images: [URL] = []
            while let candidate = iterator.nextObject() as? URL {
                if ComicKind.isImage(candidate.lastPathComponent), !ComicKind.isCover(candidate.lastPathComponent),
                   try candidate.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    images.append(candidate)
                }
            }
            for image in images.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                hash.update(data: Data(image.lastPathComponent.utf8))
                try hashFile(image, using: &hash)
            }
        } else {
            try hashFile(url, using: &hash)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func hashFile(_ url: URL, using hash: inout SHA256) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        hash.update(data: Data(String(length).utf8))
        try handle.seek(toOffset: 0)
        hash.update(data: try handle.read(upToCount: 32_768) ?? Data())
        if length > 32_768 {
            try handle.seek(toOffset: max(32_768, length - 32_768))
            hash.update(data: try handle.read(upToCount: 32_768) ?? Data())
        }
    }

    @discardableResult
    func createFolder(_ input: String, parent: String, remoteKey: String = "") throws -> LibraryEntry {
        guard !importing else { throw ComicError.importBusy }
        let name = try checkedName(input)
        let destination = try childPath(name, parent: parent)
        guard !files.fileExists(atPath: diskURL(destination).path) else { throw ComicError.duplicateName }
        try files.createDirectory(at: diskURL(destination), withIntermediateDirectories: false)
        let folder = LibraryEntry(name: name, parentID: parent, path: destination, kind: .folder)
        folder.remoteKey = remoteKey
        context.insert(folder)
        do { try save(refresh: true) } catch {
            try? files.removeItem(at: diskURL(destination))
            throw error
        }
        return folder
    }

    func offlineDirectory(_ title: String, remoteKey: String) throws -> String {
        let key = "folder|" + remoteKey
        if let existing = try remoteEntry(key), files.fileExists(atPath: diskURL(existing.relativePath).path) {
            return existing.id
        }
        let shelfKey = "folder|webdav-offline"
        let container: LibraryEntry
        if let existing = try remoteEntry(shelfKey), files.fileExists(atPath: diskURL(existing.relativePath).path) {
            container = existing
        } else {
            let path = try availableImportPath("离线漫画", parent: Self.rootID, keepBoth: true, folder: true)
            container = try createFolder((path as NSString).lastPathComponent, parent: Self.rootID, remoteKey: shelfKey)
        }
        let requested = validFileName(title) ? title : "远程目录"
        let path = try availableImportPath(requested, parent: container.id, keepBoth: true, folder: true)
        return try createFolder((path as NSString).lastPathComponent, parent: container.id, remoteKey: key).id
    }

    func move(_ entry: LibraryEntry, to parent: String, name input: String) throws {
        guard !importing else { throw ComicError.importBusy }
        guard !files.fileExists(atPath: journal.path) else {
            try recoverMove()
            throw ComicError.remote("目录状态已恢复，请再试一次。")
        }
        if entry.kind == .images { throw ComicError.invalidMove }
        let candidate = try checkedName(input)
        let oldExtension = (entry.name as NSString).pathExtension
        let name = ComicKind.file(entry.name) != nil && !candidate.lowercased().hasSuffix("." + oldExtension.lowercased())
            ? candidate + "." + oldExtension : candidate
        let destination = try childPath(name, parent: parent)
        if destination == entry.relativePath { return }
        let old = entry.relativePath
        guard !destination.hasPrefix(old + "/") else { throw ComicError.invalidMove }
        let newURL = diskURL(destination)
        guard !files.fileExists(atPath: newURL.path) else { throw ComicError.duplicateName }
        let change = DiskChange(id: entry.id, old: old, new: destination, parent: parent, name: name)
        try JSONEncoder().encode(change).write(to: journal, options: .atomic)
        do {
            try files.moveItem(at: diskURL(old), to: newURL)
        } catch {
            try? files.removeItem(at: journal)
            throw error
        }
        try applyMove(change)
        try files.removeItem(at: journal)
    }

    private func applyMove(_ change: DiskChange) throws {
        guard let item = try entry(change.id), item.relativePath == change.old else { return }
        let old = change.old
        let prefix = old + "/"
        let folderKind = ComicKind.images.rawValue
        var after = ""
        while true {
            let lowerBound = after
            var request = FetchDescriptor<LibraryEntry>(
                predicate: #Predicate {
                    $0.id > lowerBound &&
                    ($0.relativePath.starts(with: prefix) || ($0.relativePath == old && $0.kindValue == folderKind))
                }, sortBy: [SortDescriptor(\LibraryEntry.id)])
            request.fetchLimit = 128
            let batch = try context.fetch(request)
            guard let last = batch.last else { break }
            for descendant in batch {
                descendant.relativePath = change.new + String(descendant.relativePath.dropFirst(old.count))
            }
            after = last.id
        }
        item.name = change.name
        item.order = naturalKey(change.name) + "/" + item.id
        item.parentID = change.parent
        item.relativePath = change.new
        try save(refresh: true)
    }

    private func recoverMove() throws {
        guard files.fileExists(atPath: journal.path) else { return }
        let change = try JSONDecoder().decode(DiskChange.self, from: Data(contentsOf: journal))
        if files.fileExists(atPath: diskURL(change.new).path), !files.fileExists(atPath: diskURL(change.old).path) {
            try applyMove(change)
        }
        try files.removeItem(at: journal)
    }

    @discardableResult
    func importURL(_ source: URL, parent: String = rootID, remoteKey: String = "",
                   asName: String? = nil, keepBoth: Bool = false) async throws -> LibraryEntry? {
        // The system picker can return while foreground reconciliation is yielding.
        // Keep the user's selection and wait until the index transaction finishes.
        while refreshingFiles {
            await withCheckedContinuation { waitingForRefresh.append($0) }
        }
        try Task.checkCancellation()
        guard !importing else { throw ComicError.importBusy }
        importing = true
        defer { importing = false }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try recoverImport()
        if source.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path {
            throw ComicError.ownLibrary
        }
        do {
            return try await importItem(source, parent: parent, remoteKey: remoteKey,
                                        asName: asName, keepBoth: keepBoth, depth: 0)
        } catch {
            context.rollback()
            throw error
        }
    }

    private func importItem(_ source: URL, parent: String, remoteKey: String = "",
                            asName: String? = nil, keepBoth: Bool = false, depth: Int) async throws -> LibraryEntry? {
        try Task.checkCancellation()
        guard depth < 24 else { throw ComicError.directoryTooDeep }
        let name = try checkedName(asName ?? source.lastPathComponent)
        let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let relativePath = try availableImportPath(name, parent: parent, keepBoth: keepBoth,
                                                   folder: isDirectory)
        let target = try ownedLocalURL(relativePath)
        var targetIsDirectory: ObjCBool = false
        if files.fileExists(atPath: target.path, isDirectory: &targetIsDirectory) {
            guard isDirectory, targetIsDirectory.boolValue, !keepBoth, remoteKey.isEmpty,
                  try target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw ComicError.duplicateName
            }
            let sourcePath = source.resolvingSymlinksInPath().path
            let targetPath = target.resolvingSymlinksInPath().path
            guard !targetPath.hasPrefix(sourcePath + "/") else { throw ComicError.invalidMove }
            let existing = try indexedPath(relativePath)
            let folder = existing ?? insert(IndexedItem(name: name, kind: .folder, children: []),
                                            parent: parent, path: relativePath)
            guard folder.kind == .folder else { throw ComicError.duplicateName }
            if existing == nil { try save(refresh: true) }
            var added = 0
            defer { if added > 0 { refreshShelf() } }
            if existing == nil || sourcePath == targetPath {
                try await reconcileDirectory(target, path: relativePath, parent: folder.id,
                                             depth: depth, added: &added)
            }
            if sourcePath == targetPath {
                return existing == nil || added > 0 ? folder : nil
            }
            let merged = try await mergeDirectory(source, into: folder, depth: depth)
            if merged { refreshShelf() }
            return existing == nil || added > 0 || merged ? folder : nil
        }
        let temporary = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: temporary) }
        let staged = temporary.appending(path: target.lastPathComponent)
        let task = Task.detached(priority: .userInitiated) {
            try Self.prepareImport(source: source, staged: staged)
        }
        let plan = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        let pending = DiskImport(parent: parent, path: relativePath, remoteKey: remoteKey)
        try JSONEncoder().encode(pending).write(to: importJournal, options: .atomic)
        let first: LibraryEntry
        do {
            try files.moveItem(at: staged, to: target)
            first = insert(plan, parent: parent, path: relativePath, remoteKey: remoteKey)
            try save(refresh: true)
        } catch {
            context.rollback()
            if files.fileExists(atPath: target.path) && !files.fileExists(atPath: staged.path) {
                try? files.removeItem(at: target)
            }
            throw error
        }
        try? files.removeItem(at: importJournal)
        if plan.kind == .folder && !remoteKey.isEmpty { return try remoteEntry(remoteKey) }
        return first
    }

    private func recoverImport() throws {
        guard files.fileExists(atPath: importJournal.path) else { return }
        let pending = try JSONDecoder().decode(DiskImport.self, from: Data(contentsOf: importJournal))
        let target = diskURL(pending.path)
        if files.fileExists(atPath: target.path), try indexedPath(pending.path) == nil {
            let plan = try Self.index(target, depth: 0)
            _ = insert(plan, parent: pending.parent, path: pending.path, remoteKey: pending.remoteKey)
            try save(refresh: true)
        }
        try files.removeItem(at: importJournal)
    }

    private func mergeDirectory(_ source: URL, into folder: LibraryEntry, depth: Int) async throws -> Bool {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let iterator = files.enumerator(at: source, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { throw ComicError.missingFile }
        var added = false
        while let child = iterator.nextObject() as? URL {
            try Task.checkCancellation()
            let name = child.lastPathComponent
            guard name != "__MACOSX", let values = try? child.resourceValues(forKeys: keys),
                  values.isSymbolicLink != true else { continue }
            if values.isDirectory == true || (values.isRegularFile == true && ComicKind.file(name) != nil) {
                do {
                    if try await importItem(child, parent: folder.id, depth: depth + 1) != nil { added = true }
                } catch ComicError.duplicateName {
                    continue
                } catch ComicError.emptyImport {
                    continue
                }
            } else if values.isRegularFile == true && ComicKind.isImage(name) {
                let target = try ownedLocalURL(folder.relativePath + "/" + name)
                guard !files.fileExists(atPath: target.path) else { continue }
                let scratch = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
                try files.createDirectory(at: scratch, withIntermediateDirectories: false)
                defer { try? files.removeItem(at: scratch) }
                let staged = scratch.appending(path: name)
                let copy = Task.detached(priority: .userInitiated) {
                    try Self.coordinatedRead(child) { try FileManager.default.copyItem(at: $0, to: staged) }
                }
                try await copy.value
                try Task.checkCancellation()
                do { try files.moveItem(at: staged, to: target) }
                catch CocoaError.fileWriteFileExists { continue }
                added = true
                if !ComicKind.isCover(name), try addImageChapter(path: folder.relativePath, parent: folder.id) {
                    try save(refresh: true)
                }
            }
        }
        return added
    }

    /// Files can put new chapters inside a directory that already has a library record.
    /// Walk the local filesystem incrementally and add metadata without moving the files.
    func refreshLocalFiles() async throws {
        guard !importing else { return }
        importing = true
        refreshingFiles = true
        var added = 0
        defer {
            refreshingFiles = false
            importing = false
            if added > 0 { refreshShelf() }
            let waiting = waitingForRefresh
            waitingForRefresh.removeAll()
            for waiter in waiting { waiter.resume() }
        }
        do {
            try recoverImport()
            try await reconcileDirectory(root, path: "", parent: Self.rootID, depth: 0, added: &added)
        } catch {
            context.rollback()
            throw error
        }
    }

    private func reconcileDirectory(_ directory: URL, path: String, parent: String, depth: Int,
                                    added: inout Int) async throws {
        guard depth < 24 else { return }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let iterator = files.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return }
        var pending = 0
        var visited = 0
        var hasImages = false

        func commit() throws {
            guard pending > 0 else { return }
            try save()
            added += pending
            pending = 0
        }

        while let child = iterator.nextObject() as? URL {
            try Task.checkCancellation()
            visited += 1
            if visited == Self.pageSize {
                try commit()
                visited = 0
                await Task.yield()
            }
            let name = child.lastPathComponent
            guard name != "__MACOSX", let values = try? child.resourceValues(forKeys: keys),
                  values.isSymbolicLink != true else { continue }
            let childPath = path.isEmpty ? name : path + "/" + name
            if values.isDirectory == true {
                let existing = try indexedPath(childPath)
                let folder = existing ?? insert(IndexedItem(name: name, kind: .folder, children: []),
                                                parent: parent, path: childPath)
                guard folder.kind == .folder else { continue }
                if existing == nil { pending += 1 }
                try commit()
                try await reconcileDirectory(child, path: childPath, parent: folder.id, depth: depth + 1, added: &added)
            } else if values.isRegularFile == true {
                if let kind = ComicKind.file(name), try indexedPath(childPath) == nil {
                    _ = insert(IndexedItem(name: name, kind: kind, children: []), parent: parent, path: childPath)
                    pending += 1
                } else if ComicKind.isImage(name), !ComicKind.isCover(name) {
                    hasImages = true
                }
            }
        }
        if hasImages, !parent.isEmpty, try addImageChapter(path: path, parent: parent) { pending += 1 }
        try commit()
    }

    private func addImageChapter(path: String, parent: String) throws -> Bool {
        let kind = ComicKind.images.rawValue
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate {
            $0.parentID == parent && $0.kindValue == kind
        })
        request.fetchLimit = 1
        guard try context.fetch(request).isEmpty else { return false }
        _ = insert(IndexedItem(name: "本目录图片", kind: .images, children: []), parent: parent, path: path)
        return true
    }

    func importSharedFiles() async throws -> (count: Int, single: LibraryEntry?) {
        guard let iterator = files.enumerator(at: documents, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return (0, nil) }
        var imported = 0
        var first: LibraryEntry?
        while let source = iterator.nextObject() as? URL {
            try Task.checkCancellation()
            guard source.lastPathComponent != root.lastPathComponent else { continue }
            let isFolder = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            guard isFolder || ComicKind.file(source.lastPathComponent) != nil else { continue }
            do {
                if let item = try await importURL(source) {
                    if imported == 0 { first = item }
                    imported += 1
                }
            } catch ComicError.duplicateName {
                continue
            } catch ComicError.emptyImport {
                continue
            }
        }
        return (imported, imported == 1 ? first : nil)
    }

    private func availableImportPath(_ name: String, parent: String, keepBoth: Bool, folder: Bool) throws -> String {
        let initial = try childPath(name, parent: parent)
        guard keepBoth else { return initial }
        let ext = folder ? "" : (name as NSString).pathExtension
        let stem = folder ? name : (name as NSString).deletingPathExtension
        var candidate = initial
        var number = 2
        while files.fileExists(atPath: diskURL(candidate).path) {
            let suffixed = ext.isEmpty ? "\(stem) (\(number))" : "\(stem) (\(number)).\(ext)"
            candidate = try childPath(suffixed, parent: parent)
            number += 1
        }
        return candidate
    }

    private func indexedPath(_ path: String) throws -> LibraryEntry? {
        let imageKind = ComicKind.images.rawValue
        var request = FetchDescriptor<LibraryEntry>(predicate: #Predicate { $0.relativePath == path && $0.kindValue != imageKind })
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    private func restoreUnindexedRoots() throws {
        guard let iterator = files.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return }
        while let source = iterator.nextObject() as? URL {
            let path = source.lastPathComponent
            guard try indexedPath(path) == nil else { continue }
            if let plan = try? Self.index(source, depth: 0) { _ = insert(plan, parent: Self.rootID, path: path) }
        }
        try save()
    }

    private func insert(_ record: IndexedItem, parent: String, path: String, remoteKey: String = "") -> LibraryEntry {
        let item = LibraryEntry(name: record.name, parentID: parent, path: path, kind: record.kind)
        if record.kind != .folder { item.remoteKey = remoteKey }
        context.insert(item)
        for child in record.children {
            let childPath = child.kind == .images ? path : path + "/" + child.name
            _ = insert(child, parent: item.id, path: childPath,
                       remoteKey: child.kind == .images ? remoteKey : "")
        }
        return item
    }

    private func childPath(_ name: String, parent: String) throws -> String {
        if parent.isEmpty { return name }
        guard let folder = try entry(parent), folder.kind == .folder else { throw ComicError.missingFile }
        return folder.relativePath + "/" + name
    }

    func diskURL(_ path: String) -> URL {
        root.appending(path: path)
    }

    private func checkedName(_ input: String) throws -> String {
        let result = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validFileName(result) else { throw ComicError.invalidName }
        return result
    }

    private func save(refresh: Bool = false) throws {
        do {
            try context.save()
            if refresh { revision += 1 }
        } catch {
            context.rollback()
            throw error
        }
    }

    nonisolated private static func coordinatedRead<T>(_ source: URL, _ read: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
            result = Result { try read(url) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw ComicError.missingFile }
        return try result.get()
    }

    nonisolated private static func prepareImport(source: URL, staged: URL) throws -> IndexedItem {
        try coordinatedRead(source) { url in
            let plan = try index(url, depth: 0)
            guard plan.containsComic else { throw ComicError.emptyImport }
            try copy(plan, from: url, to: staged)
            return IndexedItem(name: staged.lastPathComponent, kind: plan.kind, children: plan.children)
        }
    }

    nonisolated private static func index(_ url: URL, depth: Int) throws -> IndexedItem {
        try Task.checkCancellation()
        guard depth < 24 else { throw ComicError.directoryTooDeep }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let values = try url.resourceValues(forKeys: keys)
        let name = url.lastPathComponent
        guard values.isSymbolicLink != true else { throw ComicError.missingFile }
        if values.isDirectory != true {
            guard values.isRegularFile == true, let kind = ComicKind.file(name) else { throw ComicError.missingFile }
            return IndexedItem(name: name, kind: kind, children: [])
        }
        let files = FileManager.default
        guard let iterator = files.enumerator(at: url, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { throw ComicError.missingFile }
        var children: [IndexedItem] = []
        var hasPages = false
        while let child = iterator.nextObject() as? URL {
            try Task.checkCancellation()
            let childName = child.lastPathComponent
            guard childName != "__MACOSX" else { continue }
            let values = try child.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { continue }
            if values.isDirectory == true || (values.isRegularFile == true && ComicKind.file(childName) != nil) {
                children.append(try index(child, depth: depth + 1))
            } else if values.isRegularFile == true, ComicKind.isImage(childName), !ComicKind.isCover(childName) {
                hasPages = true
            }
        }
        if hasPages { children.append(IndexedItem(name: "本目录图片", kind: .images, children: [])) }
        return IndexedItem(name: name, kind: .folder, children: children)
    }

    nonisolated private static func copy(_ item: IndexedItem, from source: URL, to target: URL) throws {
        try Task.checkCancellation()
        let files = FileManager.default
        if item.kind != .folder {
            try files.copyItem(at: source, to: target)
            return
        }
        try files.createDirectory(at: target, withIntermediateDirectories: false)
        for child in item.children where child.kind != .images {
            try copy(child, from: source.appending(path: child.name), to: target.appending(path: child.name))
        }
        guard let iterator = files.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return }
        while let url = iterator.nextObject() as? URL {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isRegularFile == true, values.isSymbolicLink != true, ComicKind.isImage(url.lastPathComponent) {
                try files.copyItem(at: url, to: target.appending(path: url.lastPathComponent))
            }
        }
    }
}

struct AppStorageUsage: Sendable {
    // Resolve directory aliases once, not for every page in a large library.
    // On Apple platforms FileManager can also return the unprefixed spelling.
    private static func path(_ url: URL) -> String {
        let value = url.path
        #if canImport(Darwin)
        if value.hasPrefix("/private/var/") { return String(value.dropFirst("/private".count)) }
        #endif
        return value
    }

    struct BookFiles: Sendable {
        var epub: Int64 = 0
        var text: Int64 = 0
        var pdf: Int64 = 0
        var mobipocket: Int64 = 0
        var total: Int64 { epub + text + pdf + mobipocket }

        mutating func include(_ file: URL, bytes: Int64, folder: String) {
            // Covers, SwiftData indexes and external records belong to metadata.
            guard AppStorageUsage.path(file.deletingLastPathComponent()) == folder,
                  UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil else { return }
            switch file.pathExtension.lowercased() {
            case "epub": epub += bytes
            case "mobi", "azw": mobipocket += bytes
            case "txt": text += bytes
            case "pdf": pdf += bytes
            default: break
            }
        }
    }

    let books: BookFiles
    let received: Int64
    let wireless: Int64
    let application: Int64
    let data: Int64
    let comics: Int64
    let offline: Int64
    let inbox: Int64
    let images: Int64
    let online: Int64       // Orphaned workspaces eligible for cleanup.
    let activeOnline: Int64
    let free: Int64
    let capacity: Int64
    let partial: Bool
    var cache: Int64 { images + online + activeOnline }
    var total: Int64 { application + data }
    var other: Int64 { max(0, data - comics - inbox - books.total - received - wireless - cache) }
    var otherDevice: Int64 { max(0, capacity - free - total) }

    static func scan(dataRoot: URL, bundle: URL, library: URL, offline: URL?, cache: URL, temporary: URL, ownedData: [URL] = []) throws -> Self {
        let fs = FileManager.default
        let attributes = try? fs.attributesOfFileSystem(forPath: dataRoot.path)
        var partial = false
        func measure(_ url: URL) throws -> Int64 {
            try measuredBytes(at: url, ignoreUnavailable: true, unavailable: { partial = true })
        }
        var online: Int64 = 0, wireless: Int64 = 0, activeOnline: Int64 = 0
        do {
            try visitTemporaryFolders(in: temporary) { folder, kind in
                switch kind {
                case .onlinePDF:
                    if OnlinePDFFolder.isActive(folder) { activeOnline += try measure(folder) }
                    else { online += try measure(folder) }
                case .wireless: wireless += try measure(folder)
                }
            }
        }
        catch { if skippable(error) { partial = true } else { throw error } }
        let imageBytes = try measure(cache)
        // Count each file once. Offline comics are a subset of the comic folder,
        // even if a user moved that folder under a different comic series.
        let documents = dataRoot.resolvingSymlinksInPath().appending(path: "Documents", directoryHint: .isDirectory)
        let libraryPrefix = path(library.resolvingSymlinksInPath()) + "/"
        let offlinePrefix = offline.map { path($0.resolvingSymlinksInPath()) + "/" }
        var comicBytes: Int64 = 0, offlineBytes: Int64 = 0
        let allDocuments = try measuredBytes(at: documents, ignoreUnavailable: true, unavailable: { partial = true }) { file, bytes in
            let name = path(file)
            guard name.hasPrefix(libraryPrefix) else { return }
            comicBytes += bytes
            if let offlinePrefix, name.hasPrefix(offlinePrefix) { offlineBytes += bytes }
        }
        let received = allDocuments - comicBytes
        var dataBytes = allDocuments + imageBytes + online + activeOnline + wireless
        var inboxBytes: Int64 = 0
        var books = BookFiles()
        for url in Set(ownedData.map(\.standardizedFileURL)) {
            if url.lastPathComponent == "Books" {
                let folder = path(url)
                dataBytes += try measuredBytes(at: url, ignoreUnavailable: true, unavailable: { partial = true }) {
                    books.include($0, bytes: $1, folder: folder)
                }
            } else if url.lastPathComponent == "DownloadInbox" {
                inboxBytes = try measure(url)
                dataBytes += inboxBytes
            } else { dataBytes += try measure(url) }
        }
        let appBytes = try measure(bundle)
        return .init(books: books, received: received, wireless: wireless,
                     application: appBytes, data: dataBytes, comics: comicBytes,
                     offline: offlineBytes, inbox: inboxBytes, images: imageBytes, online: online, activeOnline: activeOnline,
                     free: (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0,
                     capacity: (attributes?[.systemSize] as? NSNumber)?.int64Value ?? 0, partial: partial)
    }

    private static func skippable(_ error: Error) -> Bool {
        let value = error as NSError
        if value.domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(value.code) { return true }
        if value.domain == NSPOSIXErrorDomain && [1, 2, 13].contains(value.code) { return true }
        if let underlying = value.userInfo[NSUnderlyingErrorKey] as? Error { return skippable(underlying) }
        return false
    }

    /// Stream directory metadata; never decode comic pages or collect all paths.
    static func bytes(at url: URL) throws -> Int64 {
        try measuredBytes(at: url, ignoreUnavailable: false, unavailable: {})
    }

    private static func measuredBytes(at url: URL, ignoreUnavailable: Bool, unavailable: @escaping () -> Void,
                                      onFile: ((URL, Int64) -> Void)? = nil) throws -> Int64 {
        let fs = FileManager.default
        guard fs.fileExists(atPath: url.path) else { return 0 }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
        func size(_ candidate: URL) throws -> Int64 {
            let value = try candidate.resourceValues(forKeys: keys)
            guard value.isRegularFile == true, value.isSymbolicLink != true else { return 0 }
            let bytes = Int64(value.totalFileAllocatedSize ?? value.fileAllocatedSize ?? value.fileSize ?? 0)
            onFile?(candidate, bytes)
            return bytes
        }
        let attributes: URLResourceValues
        do { attributes = try url.resourceValues(forKeys: keys) }
        catch { if ignoreUnavailable && skippable(error) { unavailable(); return 0 }; throw error }
        guard attributes.isSymbolicLink != true else { return 0 }
        if attributes.isRegularFile == true { return try size(url) }
        var failure: Error?
        guard let iterator = fs.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, error in
            if ignoreUnavailable && skippable(error) { unavailable(); return true }
            failure = error; return false
        }) else {
            if ignoreUnavailable { unavailable(); return 0 }
            throw ComicError.missingFile
        }
        var total: Int64 = 0
        while let item = iterator.nextObject() as? URL {
            try Task.checkCancellation()
            do { total += try size(item) }
            catch {
                if ignoreUnavailable && skippable(error) { unavailable(); iterator.skipDescendants() }
                else { throw error }
            }
        }
        if let failure { throw failure }
        return total
    }

    private enum TemporaryKind: String, CaseIterable {
        case onlinePDF = "OnlinePDF-"
        case wireless = "WiFi-"
    }

    private static func visitTemporaryFolders(in temporary: URL, only: TemporaryKind? = nil,
                                              body: (URL, TemporaryKind) throws -> Void) throws {
        guard let iterator = FileManager.default.enumerator(at: temporary, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsSubdirectoryDescendants]) else { return }
        while let url = iterator.nextObject() as? URL {
            let name = url.lastPathComponent
            try Task.checkCancellation()
            guard let kind = TemporaryKind.allCases.first(where: { name.hasPrefix($0.rawValue) }),
                  only == nil || kind == only,
                  UUID(uuidString: String(name.dropFirst(kind.rawValue.count))) != nil else { continue }
            do {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values.isDirectory == true, values.isSymbolicLink != true { try body(url, kind) }
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                // The owner can finish and release its folder during enumeration.
                continue
            }
        }
    }

    static func clearOnlineFiles(in temporary: URL) throws {
        try visitTemporaryFolders(in: temporary, only: .onlinePDF) { folder, _ in
            guard !OnlinePDFFolder.isActive(folder) else { return }
            try FileManager.default.removeItem(at: folder)
        }
    }
}
