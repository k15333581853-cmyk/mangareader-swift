import Foundation
import SwiftData
import Observation
import CryptoKit
import ImageIO
import PDFKit
import UIKit

// Books have a separate store and a private copy of each document. The old
// comic catalog, series hierarchy and existing PDF positions stay untouched.
@Model final class EbookItem {
    @Attribute(.unique) var id: String
    @Attribute(.unique) var digest: String
    var title: String
    var author: String
    var format: String
    var length: Int
    var pinOrder: Int = 0
    var shelfTags: String = ""
    var shelfIntro: String = ""
    @Attribute(.externalStorage) var customCover: Data?
    var groupName: String = ""
    var orderKey: String
    var searchKey: String
    var addedKey: String
    var hidden: Bool
    var lastRead: Date
    var progress: Data
    var marks: Data
    @Attribute(.externalStorage) var thumbnail: Data?

    init(id: String, digest: String, title: String, author: String, format: String, length: Int, thumbnail: Data?) {
        self.id = id
        self.digest = digest
        self.title = title
        self.author = author
        self.format = format
        self.length = length
        self.thumbnail = thumbnail
        orderKey = naturalKey(title) + "/" + id
        searchKey = (title + " " + author).lowercased()
        addedKey = String(Int64(Date.now.timeIntervalSince1970 * 1000)) + "/" + id
        hidden = false
        lastRead = .distantPast
        progress = Data()
        marks = Data()
    }

    var url: URL { Self.root.appending(path: id + "." + format) }
    static var root: URL { URL.applicationSupportDirectory.appending(path: "Books", directoryHint: .isDirectory) }
    var isPDF: Bool { format == "pdf" }
    var reference: ReadingSubject { ReadingSubject(id: id, key: "ebook|" + id) }
    var record: ReadingRecord { (try? JSONDecoder().decode(ReadingRecord.self, from: progress)) ?? .init() }
    var bookmarks: [ReaderBookmark] { (try? JSONDecoder().decode([ReaderBookmark].self, from: marks)) ?? [] }
    var position: String {
        let unit = isPDF || ["cbz", "zip"].contains(format) ? "页" : "章"
        return lastRead == .distantPast ? "共 \(length) \(unit)" : "第 \(record.page + 1) / \(length) \(unit)"
    }
}

private struct EbookImport: Sendable {
    let file: URL
    let digest: String
    let title: String
    let author: String
    let length: Int
    let thumbnail: Data?

    // Use a coordinated copy before leaving the file provider. Hash the copy
    // in chunks so that importing a large PDF doesn't load it all into RAM.
    static func prepare(_ source: URL, folder: URL) throws -> Self {
        let ext = source.pathExtension.lowercased()
        let limit = EbookStore.byteLimit(ext)
        guard limit > 0, source.isFileURL, validFileName(source.lastPathComponent) else {
            throw ComicError.remote("书库支持 EPUB、TXT、PDF 和未加密的 MOBI / AZW 文件。")
        }
        let copy = folder.appending(path: source.lastPathComponent)
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var problem: NSError?
        var outcome: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &problem) { local in
            outcome = Result {
                let values = try local.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw ComicError.remote("请选择单个图书文件。")
                }
                guard let size = values.fileSize, size > 0, Int64(size) <= limit else {
                    throw ComicError.remote("文件为空或超过 \(limit >> 20) MB。")
                }
                try FileManager.default.copyItem(at: local, to: copy)
            }
        }
        if let problem { throw problem }
        guard let outcome else { throw ComicError.remote("无法读取文件，请先下载到本机。") }
        try outcome.get()
        let reader = try FileHandle(forReadingFrom: copy)
        defer { try? reader.close() }
        var hash = SHA256()
        var bytes: Int64 = 0
        while let chunk = try reader.read(upToCount: 512 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            bytes += Int64(chunk.count)
            guard bytes <= limit else { throw ComicError.remote("文件太大，无法导入。") }
            hash.update(data: chunk)
        }
        let digest = Data(hash.finalize()).base64EncodedString()
        let fallback = source.deletingPathExtension().lastPathComponent
        if ext == "pdf" {
            guard let document = PDFDocument(url: copy), !document.isLocked,
                  document.pageCount > 0, let first = document.page(at: 0) else {
                throw ComicError.remote("无法打开 PDF，请检查文件是否损坏或需要密码。")
            }
            let bounds = first.bounds(for: .cropBox).standardized.size
            let rotated = first.rotation % 180 != 0
            let width = rotated ? bounds.height : bounds.width
            let height = rotated ? bounds.width : bounds.height
            guard width.isFinite, height.isFinite, width > 0, height > 0 else { throw ComicError.unreadablePDF }
            let edge = max(width, height)
            let size = CGSize(width: max(1, width / edge * 460), height: max(1, height / edge * 460))
            let cover = first.thumbnail(of: size, for: .cropBox).jpegData(compressionQuality: 0.8)
            return Self(file: copy, digest: digest, title: fallback, author: "", length: document.pageCount, thumbnail: cover)
        }
        let content = try EbookContent.load(copy)
        EbookReadingCache.shared.store(content, source: copy, digest: digest)
        let title = content.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let thumbnail = content.cover.flatMap { data -> Data? in
            guard let image = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 460] as CFDictionary
            guard let cover = CGImageSourceCreateThumbnailAtIndex(image, 0, opts) else { return nil }
            return UIImage(cgImage: cover).jpegData(compressionQuality: 0.85)
        }
        return Self(file: copy, digest: digest, title: String((title.isEmpty ? fallback : title).prefix(256)),
                    author: String(content.author.prefix(120)), length: content.chapters.count, thumbnail: thumbnail)
    }
}

@Observable @MainActor final class EbookStore {
    @ObservationIgnored private var context: ModelContext?
    private(set) var revision = 0
    var opened: EbookItem?
    private(set) var groups = UserDefaults.standard.stringArray(forKey: "ebook.shelfGroups") ?? [] {
        didSet { UserDefaults.standard.set(groups, forKey: "ebook.shelfGroups") }
    }

    func groupCount(_ group: String) throws -> Int {
        let all = group.isEmpty
        return try database().fetchCount(FetchDescriptor<EbookItem>(predicate: #Predicate {
            !$0.hidden && (all || $0.groupName == group)
        }))
    }

    func createGroup(_ name: String) throws {
        guard !name.isEmpty, name.count <= 100 else { throw ComicError.invalidName }
        guard !groups.contains(name) else { throw ComicError.duplicateName }
        groups.insert(name, at: 0)
    }

    func changeGroup(_ old: String, to name: String) throws {
        guard let index = groups.firstIndex(of: old), name.count <= 100 else { throw ComicError.invalidName }
        if old == name { return }
        guard !groups.contains(name) else { throw ComicError.duplicateName }
        let db = try database()
        var last = ""
        do {
            while true {
                let cursor = last
                var query = FetchDescriptor<EbookItem>(predicate: #Predicate {
                    $0.groupName == old && $0.id > cursor
                }, sortBy: [SortDescriptor(\EbookItem.id)])
                query.fetchLimit = 32
                let batch = try db.fetch(query)
                for book in batch {
                    book.groupName = name
                    book.searchKey = [book.title, book.author, book.shelfTags, name].joined(separator: " ").lowercased()
                }
                guard batch.count == 32, let next = batch.last?.id else { break }
                last = next
            }
            try persist(db)
        } catch { db.rollback(); throw error }
        if name.isEmpty { groups.remove(at: index) } else { groups[index] = name }
    }


    nonisolated static func byteLimit(_ ext: String) -> Int64 {
        switch ext.lowercased() {
        case "pdf", "cbz", "zip": return 1024 << 20
        case "epub", "mobi", "azw": return 256 << 20
        case "txt": return 32 << 20
        default: return 0
        }
    }

    private func database() throws -> ModelContext {
        if let context { return context }
        try FileManager.default.createDirectory(at: EbookItem.root, withIntermediateDirectories: true)
        let config = ModelConfiguration("Books", url: EbookItem.root.appending(path: "Catalog.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: EbookItem.self, configurations: config)
        let db = ModelContext(container)
        db.autosaveEnabled = false
        context = db
        return db
    }

    private func persist(_ db: ModelContext) throws {
        do { try db.save() }
        catch { db.rollback(); throw error }
        revision &+= 1
    }

    func entry(_ id: String) throws -> EbookItem? {
        var request = FetchDescriptor<EbookItem>(predicate: #Predicate { $0.id == id })
        request.fetchLimit = 1
        return try database().fetch(request).first
    }

    func recent() throws -> EbookItem? {
        let cutoff = Date.distantPast
        var request = FetchDescriptor<EbookItem>(predicate: #Predicate { !$0.hidden && $0.lastRead > cutoff },
            sortBy: [SortDescriptor(\EbookItem.lastRead, order: .reverse), SortDescriptor(\EbookItem.id)])
        request.fetchLimit = 1
        return try database().fetch(request).first
    }

    func page(after: String?, query: String, byName: Bool, hidden: Bool, group: String = "", limit: Int = 24) throws -> (items: [EbookItem], next: String?) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = term.isEmpty, anyGroup = group.isEmpty
        let pin = after == nil ? -2 : (after?.first == "p" ? -1 : 0)
        let pivot = String((after ?? "").dropFirst())
        let count = min(48, max(1, limit))
        var request: FetchDescriptor<EbookItem>
        if byName {
            request = FetchDescriptor<EbookItem>(predicate: #Predicate {
                $0.hidden == hidden && (anyGroup || $0.groupName == group) &&
                ($0.pinOrder > pin || ($0.pinOrder == pin && $0.orderKey > pivot)) &&
                (all || $0.searchKey.contains(term))
            }, sortBy: [SortDescriptor(\EbookItem.pinOrder), SortDescriptor(\EbookItem.orderKey)])
        } else {
            request = FetchDescriptor<EbookItem>(predicate: #Predicate {
                $0.hidden == hidden && (anyGroup || $0.groupName == group) &&
                ($0.pinOrder > pin || ($0.pinOrder == pin && $0.addedKey < pivot)) &&
                (all || $0.searchKey.contains(term))
            }, sortBy: [SortDescriptor(\EbookItem.pinOrder), SortDescriptor(\EbookItem.addedKey, order: .reverse)])
        }
        request.fetchLimit = count + 1
        var items = try database().fetch(request)
        if items.count <= count { return (items, nil) }
        items.removeLast()
        guard let last = items.last else { return (items, nil) }
        return (items, (last.pinOrder < 0 ? "p" : "n") + (byName ? last.orderKey : last.addedKey))
    }

    @discardableResult func add(_ source: URL, group: String? = nil) async throws -> EbookItem {
        let db = try database()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let task = Task.detached(priority: .userInitiated) { try EbookImport.prepare(source, folder: folder) }
        let result = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        try Task.checkCancellation()
        if let group, !group.isEmpty, !groups.contains(group) { throw ComicError.invalidName }
        func assign(_ book: EbookItem) {
            guard let group else { return }
            book.groupName = group
            book.searchKey = [book.title, book.author, book.shelfTags, group].joined(separator: " ").lowercased()
        }
        let digest = result.digest
        var request = FetchDescriptor<EbookItem>(predicate: #Predicate { $0.digest == digest })
        request.fetchLimit = 1
        if let existing = try db.fetch(request).first {
            if !FileManager.default.fileExists(atPath: existing.url.path) {
                try FileManager.default.moveItem(at: result.file, to: existing.url)
            }
            existing.hidden = false
            assign(existing)
            try persist(db)
            return existing
        }
        let item = EbookItem(id: UUID().uuidString, digest: digest, title: result.title, author: result.author,
                             format: source.pathExtension.lowercased(), length: result.length, thumbnail: result.thumbnail)
        assign(item)
        let destination = item.url
        try FileManager.default.moveItem(at: result.file, to: destination)
        db.insert(item)
        do { try persist(db) }
        catch { try? FileManager.default.removeItem(at: destination); throw error }
        return item
    }

    func updateShelf(_ item: EbookItem) throws {
        item.orderKey = naturalKey(item.title) + "/" + item.id
        item.searchKey = [item.title, item.author, item.shelfTags, item.groupName].joined(separator: " ").lowercased()
        try persist(database())
        if !item.groupName.isEmpty && !groups.contains(item.groupName) { groups.insert(item.groupName, at: 0) }
    }

    func removeCopy(_ item: EbookItem) throws {
        let db = try database()
        let source = item.url
        let files = FileManager.default
        guard source.deletingLastPathComponent().standardizedFileURL.path == EbookItem.root.standardizedFileURL.path,
              UUID(uuidString: item.id) != nil, Self.byteLimit(item.format) > 0 else { throw ComicError.invalidMove }
        let digest = item.digest
        let staged = EbookItem.root.appending(path: ".deleted-" + UUID().uuidString)
        let exists = files.fileExists(atPath: source.path)
        if exists { try files.moveItem(at: source, to: staged) }
        db.delete(item)
        do { try persist(db) }
        catch {
            if exists { try files.moveItem(at: staged, to: source) }
            throw error
        }
        EPUBSession.discardParked()
        EbookReadingCache.shared.remove(digest: digest)
        if exists { try files.removeItem(at: staged) }
    }

    func setHidden(_ hidden: Bool, for item: EbookItem) throws {
        let db = try database()
        item.hidden = hidden
        try persist(db)
    }

    func save(_ book: EbookItem, record: ReadingRecord) throws {
        let db = try database()
        book.progress = try JSONEncoder().encode(record)
        book.lastRead = .now
        try persist(db)
    }

    func save(_ book: EbookItem, bookmarks: [ReaderBookmark]) throws {
        let db = try database()
        book.marks = try JSONEncoder().encode(bookmarks)
        try persist(db)
        try ReadingStatisticsStore.shared.syncNotes(subject: book.reference, bookmarks: bookmarks)
    }
}
