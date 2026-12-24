import CoreGraphics
import Foundation
import SwiftData

@main
@MainActor
enum ImportCheck {
    static func main() async throws {
        guard shelfChapterCaption("001-050.pdf") == "第 1–50 话",
              shelfChapterCaption("051～100.cbz") == "第 51–100 话",
              shelfChapterCaption("第 1 话 050.pdf") == "第 1 话 · 050",
              shelfChapterCaption("28-雾中来信.zip") == "第 28 话 · 雾中来信" else {
            throw ComicError.remote("合订本标题解析失败")
        }
        let fs = FileManager.default
        let scratch = fs.temporaryDirectory.appending(path: "MangaReader-Import-" + UUID().uuidString)
        let source = scratch.appending(path: "漫画-" + UUID().uuidString)
        let nested = source.appending(path: "章节")
        try fs.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: scratch) }
        try checkStorage(scratch.appending(path: "storage-check"))
        let pdf = source.appending(path: "1.姐姐.pdf")
        try makePDF(pdf)
        try makePDF(nested.appending(path: "2.姐姐.pdf"))

        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let store = try LibraryStore(container: ModelContainer(for: LibraryEntry.self, configurations: configuration),
                                     documentsDirectory: scratch.appending(path: "Documents"))
        let before = store.revision
        guard let folder = try await store.importURL(source), folder.kind == .folder else {
            throw ComicError.emptyImport
        }
        guard store.revision > before else { throw ComicError.missingFile }
        let children = try store.children(folder.id).items
        guard children.count == 2,
              let direct = children.first(where: { $0.kind == .pdf }),
              let subfolder = children.first(where: { $0.kind == .folder }),
              try store.children(subfolder.id).items.first?.name == "2.姐姐.pdf" else {
            throw ComicError.missingFile
        }
        guard try Data(contentsOf: store.reference(direct).url) == Data(contentsOf: pdf) else {
            throw ComicError.missingFile
        }
        try await checkContinuations(store, folder: folder, subfolder: subfolder, original: direct)
        guard let single = try await store.importURL(pdf, parent: folder.id, keepBoth: true),
              single.name == "1.姐姐 (2).pdf", single.kind == .pdf else { throw ComicError.duplicateName }

        let empty = scratch.appending(path: "没有漫画")
        try fs.createDirectory(at: empty.appending(path: "子目录"), withIntermediateDirectories: true)
        do {
            _ = try await store.importURL(empty)
            throw ComicError.missingFile
        } catch ComicError.emptyImport {
            guard !fs.fileExists(atPath: store.diskURL(empty.lastPathComponent).path) else { throw ComicError.missingFile }
        }
        let remoteSource = DAVSource(name: "Remote", root: URL(string: "https://nas.example.com/dav/")!, username: "reader")
        let remote = DAVItem(url: remoteSource.root.appending(path: "book.pdf"), name: "book.pdf", folder: false, bytes: nil)
        let online = try store.onlinePDF(remote, source: remoteSource)
        guard store.reference(online).isRemote, store.reference(online).url == remote.url,
              try store.onlinePDF(remote, source: remoteSource).id == online.id else { throw ComicError.missingFile }
        try store.updateProgress(online, record: ReadingRecord(key: "9", page: 9, fraction: 0, style: .leftToRight))
        try store.toggleBookmark(online, page: 9, key: "9")
        guard let offline = try await store.importURL(pdf, remoteKey: remoteSource.key(remote.url), keepBoth: true) else {
            throw ComicError.missingFile
        }
        try store.adoptOnlineHistory(into: offline)
        guard offline.reading.page == 9, offline.bookmarks.first?.pageKey == "9",
              !store.reference(offline).isRemote, online.lastRead == .distantPast else { throw ComicError.missingFile }
        try store.clearHistory(offline)
        try store.adoptOnlineHistory(into: offline)
        guard offline.readingData.isEmpty, offline.reading.page == 0, offline.bookmarks.first?.pageKey == "9"
        else { throw ComicError.remote("Reimport restored a cleared page") }
        try await checkBackscroll(store, source: scratch.appending(path: "双向卷轴"))
        try await checkGroupedVolumes(store, source: scratch.appending(path: "分卷检查"))
        try await checkImageVolumes(store, source: scratch.appending(path: "合订本"))
        print("PASS: online history metadata, stable identity, and progress/bookmark handoff to offline copy")
        // Also cover the old clear action: history hidden, position still stored.
        direct.lastRead = .distantPast
        direct.readingData = try JSONEncoder().encode(ReadingRecord(key: "15", page: 15, fraction: 0.65))
        try store.updateProgress(single, record: ReadingRecord(key: "8", page: 8, fraction: 0.4))
        guard try store.clearAllHistory() >= 2, try store.clearAllHistory() == 0 else { throw ComicError.missingFile }
        for chapter in [direct, single] {
            guard let reopened = try store.entry(chapter.id), reopened.reading.page == 0,
                  reopened.reading.key.isEmpty, reopened.reading.fraction == 0,
                  reopened.lastRead == .distantPast else { throw ComicError.missingFile }
        }
        guard offline.bookmarks.first?.pageKey == "9" else { throw ComicError.missingFile }
        print("PASS: clear visible and legacy hidden chapter progress including scroll offsets, preserve bookmarks")
        print("PASS: PDF import, folder import with nested PDFs, same-name handling and empty-folder feedback")
    }

    static func checkBackscroll(_ store: LibraryStore, source: URL) async throws {
        // Force a reverse lookup over more than one normal library page.
        let fs = FileManager.default
        for number in 150...199 {
            let volume = number <= 197 ? "CBZ 第150-197话" : "CBZ 第198-200话"
            let folder = source.appending(path: volume)
            try fs.createDirectory(at: folder, withIntermediateDirectories: true)
            try makePDF(folder.appending(path: "第\(number)话.pdf"))
        }
        guard let book = try await store.importURL(source),
              let second = try store.children(book.id).items.first(where: { $0.name == "CBZ 第198-200话" }),
              let opened = try store.firstChapter(in: second), opened.name == "第198话.pdf",
              let older = try store.previousChapter(before: store.reference(opened)), older.name == "第197话.pdf",
              try store.previousChapter(before: store.reference(older))?.name == "第196话.pdf",
              try store.nextChapter(after: store.reference(older))?.id == opened.id,
              try store.nextChapter(after: store.reference(opened))?.name == "第199话.pdf",
              let first = try store.firstChapter(in: book),
              try store.previousChapter(before: store.reference(first)) == nil,
              older.readingData.isEmpty, older.lastRead == .distantPast else {
            throw ComicError.remote("直接打开第 198 话后无法双向跨卷，或预读写入了进度")
        }
        print("PASS: direct chapter 198 lookup in both directions, cross-volume tail, first chapter and untouched history")
    }

    static func checkGroupedVolumes(_ store: LibraryStore, source: URL) async throws {
        let fs = FileManager.default
        for (folder, file) in [("CBZ 第001-073话", "第073话 远行"), ("CBZ 第074-100话", "第074话 到达"),
                               ("CBZ 番外", "第001话 旅途"), ("CBZ 特别篇", "纪念")] {
            let dir = source.appending(path: folder)
            try fs.createDirectory(at: dir, withIntermediateDirectories: true)
            try makePDF(dir.appending(path: file + ".pdf"))
        }
        guard let book = try await store.importURL(source),
              let volume = try store.children(book.id).items.first(where: { $0.name == "CBZ 第001-073话" }),
              let first = try store.firstChapter(in: volume),
              try store.firstChapter(in: book)?.id == first.id,
              let following = try store.nextChapter(after: store.reference(first)),
              following.name == "第074话 到达.pdf",
              try store.previousChapter(before: store.reference(following))?.id == first.id,
              try store.previousChapter(before: store.reference(first)) == nil,
              try store.nextChapter(after: store.reference(following)) == nil,
              try store.contentsFolder(for: following).name == "CBZ 第074-100话",
              try store.volumeParent(of: volume)?.id == book.id else {
            throw ComicError.remote("分卷续读、目录定位或特别篇隔离失败")
        }
        let group = try store.chapterBatch(in: book, page: nil, descending: true, resume: following)
        guard group.currentID == following.parentID, group.total == 4 else { throw ComicError.missingFile }
        try store.setSeries(volume)
        guard try store.nextChapter(after: store.reference(first)) == nil,
              try store.previousChapter(before: store.reference(following)) == nil else { throw ComicError.missingFile }
        print("PASS: grouped chapter lookup, volume selection, extras and standalone series boundaries")
    }

    static func checkImageVolumes(_ store: LibraryStore, source: URL) async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        for name in ["001-050", "051-100"] {
            let directory = source.appending(path: name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appending(path: "01.png"))
        }
        guard let book = try await store.importURL(source),
              let first = try store.firstChapter(in: book), first.kind == .images,
              let second = try store.nextChapter(after: store.reference(first)), second.kind == .images,
              let folder = try store.entry(second.parentID), folder.name == "051-100",
              ShelfChapterName(folder.name).shortCaption == "第 51–100 话",
              try store.contentsFolder(for: second).id == book.id,
              store.reference(second).name == "051-100",
              try store.previousChapter(before: store.reference(second))?.id == first.id,
              try store.nextChapter(after: store.reference(second)) == nil else {
            throw ComicError.remote("图片合订本跨卷续读失败")
        }
        guard let owner = UUID(uuidString: book.id), let child = UUID(uuidString: folder.id),
              try store.danmakuTargets(query: book.name, after: nil).items.contains(where: { $0.id == book.id }),
              try store.danmakuCandidates(for: first).last == owner,
              try store.danmakuCandidates(for: second) == [child, owner] else { throw ComicError.missingFile }
        try store.setSeries(folder)
        guard try store.danmakuCandidates(for: second) == [child] else { throw ComicError.missingFile }
        try store.setSeries(folder)
        print("PASS: per-work danmaku inheritance stops at another series")
        let sample = source.deletingLastPathComponent().appending(path: "图片章节回看")
        for title in ["CBZ 第101-197话/第197话 远行", "CBZ 第198-200话/第198话 归港", "CBZ 第198-200话/第199话 海风"] {
            let dir = sample.appending(path: title)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try png.write(to: dir.appending(path: "001.png"))
        }
        guard let work = try await store.importURL(sample), let old = try store.firstChapter(in: work),
              let middle = try store.nextChapter(after: store.reference(old)),
              middle.readerName == "第198话 归港",
              try store.previousChapter(before: store.reference(middle))?.id == old.id,
              try store.nextChapter(after: store.reference(middle))?.readerName == "第199话 海风" else {
            throw ComicError.remote("图片章节跨卷反向查找失败")
        }
        print("PASS: image volumes and nested image chapters can cross the volume boundary in both directions")
    }

    static func checkStorage(_ root: URL) throws {
        let fs = FileManager.default
        let documents = root.appending(path: "Documents")
        let comics = documents.appending(path: "漫画")
        let downloads = comics.appending(path: "合集/下载")
        let books = root.appending(path: "Books")
        let temporary = root.appending(path: "tmp")
        let abandoned = temporary.appending(path: "OnlinePDF-" + UUID().uuidString)
        let wireless = temporary.appending(path: "WiFi-" + UUID().uuidString)
        for folder in [downloads, books, abandoned, wireless] {
            try fs.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let active = try OnlinePDFFolder(in: temporary)
        let page = active.url.appending(path: "2.pdf")
        let book = books.appending(path: UUID().uuidString + ".epub")
        let original = downloads.appending(path: "1.pdf")
        let transfer = wireless.appending(path: "inbox")
        let other = documents.appending(path: "漫画备份.zip")
        let payload = Data(repeating: 0x2A, count: 65536)
        for file in [page, book, original, transfer, other, abandoned.appending(path: "1.pdf")] {
            try payload.write(to: file)
        }
        try withExtendedLifetime(active) {
            let usage = try AppStorageUsage.scan(dataRoot: root, bundle: root.appending(path: "missing.app"),
                library: comics, offline: downloads, cache: root.appending(path: "cache"),
                temporary: temporary, ownedData: [books])
            guard usage.activeOnline > 0, usage.online > 0, usage.books.epub > 0,
                  usage.comics == usage.offline, usage.offline > 0, usage.wireless > 0,
                  usage.received > 0, usage.other == 0 else { throw ComicError.missingFile }
            try AppStorageUsage.clearOnlineFiles(in: temporary)
            guard !fs.fileExists(atPath: abandoned.path) else { throw ComicError.missingFile }
            for file in [page, book, original, transfer, other] {
                guard try Data(contentsOf: file) == payload else { throw ComicError.missingFile }
            }
        }
        print("PASS: storage categories, active PDF protection, abandoned cache cleanup and document preservation")
    }

    static func checkContinuations(_ store: LibraryStore, folder: LibraryEntry,
                                   subfolder: LibraryEntry, original: LibraryEntry) async throws {
        let fs = FileManager.default
        let source = store.reference(original).url
        let originalBytes = try Data(contentsOf: source)
        try store.updateProgress(original, record: ReadingRecord(key: "7", page: 7, fraction: 0.5, style: .vertical))
        try store.toggleBookmark(original, page: 7, key: "7")
        let revision = store.revision
        let nestedPath = store.diskURL(subfolder.relativePath)
        for chapter in 3...42 { try makePDF(nestedPath.appending(path: "\(chapter).姐姐.pdf")) }
        let externalFolder = nestedPath.appending(path: "外传")
        try fs.createDirectory(at: externalFolder, withIntermediateDirectories: false)
        try makePDF(externalFolder.appending(path: "1.外传.pdf"))
        try fs.createSymbolicLink(at: nestedPath.appending(path: "忽略.pdf"), withDestinationURL: source)

        try await store.refreshLocalFiles()
        var cursor: String?, entries: [LibraryEntry] = []
        repeat {
            let page = try store.children(subfolder.id, after: cursor)
            guard page.items.count <= 36 else { throw ComicError.missingFile }
            entries += page.items
            cursor = page.next
        } while cursor != nil
        guard store.revision > revision, entries.count == 42,
              Set(entries.map(\.id)).count == entries.count,
              entries.filter({ $0.kind == .pdf }).map(\.name) == (2...42).map({ "\($0).姐姐.pdf" }),
              let extra = entries.first(where: { $0.name == "外传" }),
              try store.children(extra.id).items.first?.name == "1.外传.pdf" else {
            throw ComicError.remote("Files additions to a nested, already indexed folder did not refresh across pages")
        }
        let target = entries[26]
        for reversed in [false, true] {
            let current = try store.chapterBatch(in: subfolder, page: nil, descending: reversed, resume: target)
            let offset = reversed ? entries.count - 27 : 26
            let expected = reversed ? Array(entries.reversed()) : entries
            guard current.total == 42, current.page == offset / 12,
                  current.items[offset % 12].id == target.id, current.currentID == target.id,
                  current.pageCount == 4 else {
                throw ComicError.remote("Incorrect chapter rank or range")
            }
            var ids: [String] = []
            for n in 0..<current.pageCount {
                let part = try store.chapterBatch(in: subfolder, page: n, descending: reversed, resume: target)
                guard part.items.count <= 12, part.next == (n < 3 ? n + 1 : nil) else {
                    throw ComicError.remote("Invalid chapter page")
                }
                ids.append(contentsOf: part.items.map(\.id))
            }
            guard ids == expected.map(\.id) else { throw ComicError.remote("Duplicated or skipped chapters") }
        }
        let filtered = try store.shelfResults(after: nil, query: folder.displayName, descending: true)
        guard filtered.items.map(\.id) == [folder.id], try store.shelfResume(folder)?.id == original.id else {
            throw ComicError.remote("Shelf search or nested resume failed")
        }
        let existingID = original.bookmarks.first?.id
        try store.saveBookmark(original, page: 7, key: "7", note: "原始笔记")
        let backup = try store.readingBackup()
        try store.saveBookmark(original, page: 7, key: "7", note: "")
        _ = try store.restoreReadingBackup(backup)
        guard original.bookmarks.first?.id == existingID, original.bookmarks.first?.note == "原始笔记" else {
            throw ComicError.remote("Restoring into an existing bookmark lost the note")
        }
        try store.saveBookmark(original, page: 7, key: "7", note: "本地更新")
        _ = try store.restoreReadingBackup(backup)
        guard original.bookmarks.first?.note == "本地更新" else {
            throw ComicError.remote("Restoring an older backup replaced a local note")
        }
        print("PASS: series rank, chapter pages, reverse order, search, and bookmark note merge")
        let refreshed = store.revision
        try await store.refreshLocalFiles()
        guard store.revision == refreshed else { throw ComicError.duplicateName }

        let inbox = store.documents.appending(path: folder.name)
        let nestedInbox = inbox.appending(path: subfolder.name)
        try fs.createDirectory(at: nestedInbox, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: inbox) }
        let file = nestedInbox.appending(path: "43.姐姐.pdf")
        try makePDF(file)
        try Data("Same-name inbox file must not replace existing chapter".utf8).write(to: inbox.appending(path: original.name))
        let imported = try await store.importSharedFiles()
        guard imported.count == 1, imported.single?.id == folder.id,
              let last = entries.filter({ $0.kind == .pdf }).last,
              try store.nextChapter(after: store.reference(last))?.name == "43.姐姐.pdf",
              try Data(contentsOf: store.diskURL(subfolder.relativePath + "/43.姐姐.pdf")) == Data(contentsOf: file),
              try store.entry(original.id)?.reading.page == 7,
              try store.entry(original.id)?.bookmarks.first?.pageKey == "7",
              try Data(contentsOf: source) == originalBytes else {
            throw ComicError.remote("Merging a same-name inbox folder failed or changed existing reading data")
        }
        let repeated = try await store.importSharedFiles()
        guard repeated.count == 0 else { throw ComicError.duplicateName }
        print("PASS: Files continuation refresh, paged nested chapters, same-name inbox merge, and saved progress/bookmark preservation")
    }

    static func makePDF(_ url: URL) throws {
        var size = CGRect(x: 0, y: 0, width: 180, height: 240)
        guard let context = CGContext(url as CFURL, mediaBox: &size, nil) else { throw ComicError.missingFile }
        context.beginPDFPage(nil)
        context.setFillColor(gray: 0.3, alpha: 1)
        context.fill(CGRect(x: 20, y: 20, width: 120, height: 160))
        context.endPDFPage()
        context.closePDF()
    }
}
