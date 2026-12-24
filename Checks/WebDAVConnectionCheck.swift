import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@main
enum WebDAVConnectionCheck {
    static func checkDownloadOptions() {
        func item(_ path: String, _ bytes: Int64?, folder: Bool = false) -> DAVItem {
            let url = URL(string: "https://example.org/" + path)!
            return DAVItem(url: url, name: url.lastPathComponent, folder: folder, bytes: bytes,
                           modified: bytes.map { Date(timeIntervalSince1970: Double($0)) })
        }
        let dir = item("a/", nil, folder: true), done = item("1.zip", 1)
        let child = item("a/b/2.zip", 9), free = item("ab/10.zip", 3), active = item("3.zip", nil)
        let input = [free, active, done, dir, child]
        let completed: Set<URL> = [done.url]
        let missing = input.filter { DAVDownloadFilter.missing.includes($0, completed: completed) }
        precondition(missing == [free, active, dir, child])
        precondition(input.filter { DAVDownloadFilter.downloaded.includes($0, completed: completed) } == [done, dir])
        let pending = DAVPendingDownloads([dir, active])
        precondition(missing.filter { !$0.folder && !pending.contains($0) } == [free])
        precondition(DAVDirectorySort.name.ordered(input, descending: false) == [dir, done, child, active, free])
        precondition(DAVDirectorySort.size.ordered(input, descending: true) == [dir, child, free, done, active])
        precondition(DAVDirectorySort.modified.ordered(input, descending: false) == [dir, done, free, child, active])
        let duplicate = item("z/1.zip", 1)
        precondition(DAVDirectorySort.name.ordered([duplicate, done], descending: true) == [done, duplicate])
        print("PASS: DAV status, folder navigation, pending jobs and stable sorting")
    }

    static func main() async throws {
        checkDownloadOptions()
        var gesture = DAVHomeGesture()
        let right = CGSize(width: 107, height: 12)
        for invalid in [CGSize(width: 58, height: 0), CGSize(width: 90, height: -85),
                        CGSize(width: -100, height: 0), CGSize(width: 4, height: 210)] {
            gesture = DAVHomeGesture()
            try require(!gesture.finish(right, at: 1), "A single swipe cannot dismiss a directory")
            try require(!gesture.finish(invalid, at: 1.2), "Invalid swipe")
            try require(!gesture.finish(right, at: 1.5), "Interrupted pair")
        }
        try require(!gesture.finish(right, at: 3), "Expired pair")
        try require(gesture.finish(right, at: 3.7), "Quick pair should return home")
        try require(!gesture.finish(right, at: 4), "Return home consumes the pair")
        print("PASS: DAV double right swipe, expiry, short, diagonal, left and vertical drags")
        try require(DownloadSearch(" \n ").matches("任意文件"), "Whitespace restores the directory")
        try require(DownloadSearch(" 朱迪 ").matches("第 353 话 朱迪.cbz"), "Partial Chinese search")
        try require(DownloadSearch(".cBz").matches("第 353 话 朱迪.CBZ"), "Case-insensitive extension")
        try require(DownloadSearch("一人").matches("一人之下"), "Folder name search")
        try require(!DownloadSearch("354").matches("第 353 话 朱迪.cbz"), "Exclude unrelated chapters")
        print("PASS: DAV and active download search by name, folder, extension and empty query")
        try await checkNestedSearch()
        try await checkImports()
        try await checkPause()
        let local = try DAVAddress.root("192.168.1.20", transport: .http, path: "dav/漫画", port: "5244")
        try require(local.absoluteString == "http://192.168.1.20:5244/dav/%E6%BC%AB%E7%94%BB/", "Separate address, path and port")
        let pasted = try DAVAddress.root("http://nas.local:5244/dav/")
        try require(pasted.absoluteString == "http://nas.local:5244/dav/", "Full local HTTP URL")
        let secure = try DAVAddress.root("https://nas.example.com/comics")
        try require(secure.absoluteString == "https://nas.example.com/comics/", "Existing HTTPS configuration")
        let ip6 = try DAVAddress.root("[fd00::1]", transport: .http, path: "dav")
        try require(ip6.absoluteString == "http://[fd00::1]/dav/", "Local IPv6")
        let child = URL(string: "book.pdf", relativeTo: local)!.absoluteURL
        try require(DAVAddress.permits(child, under: local), "Same origin and directory")
        try require(!DAVAddress.permits(URL(string: "https://192.168.1.20:5244/dav/book.pdf")!, under: local), "Different scheme rejected")
        try require(!DAVAddress.permits(URL(string: "http://192.168.1.20:5245/dav/book.pdf")!, under: local), "Different port rejected")
        try require(!DAVAddress.permits(URL(string: "http://192.168.1.20:5244/other/book.pdf")!, under: local), "Outside directory rejected")
        try reject { try DAVAddress.root("http://public.example.com/dav/") }
        try reject { try DAVAddress.root("http://8.8.8.8/dav/") }
        try reject { try DAVAddress.root("192.168.1.20", transport: .http, port: "99999") }
        try reject { try DAVAddress.root("http://nas.local/dav/%2E%2E/other") }
        try reject { try DAVAddress.root("nas.local", transport: .http, path: "dav%2foutside") }
        #if canImport(Darwin)
        if CommandLine.arguments.count == 2 {
            let root = try DAVAddress.root("127.0.0.1", transport: .http, path: "/dav", port: CommandLine.arguments[1])
            let client = DAVClient(source: DAVSource(name: "Fixture", root: root, username: "reader"), password: "local-test")
            let children = try await client.listing(root)
            try require(children.map(\.name) == ["book.pdf"], "Authenticated PROPFIND returns one child")
            let target = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: target) }
            let transfer = await DAVTransferControl()
            try await client.download(children[0], to: target, limit: 1024, control: transfer)
            let transferred = await transfer.received
            try require(transferred == 14, "Download progress ends at the actual byte count")
            try require(try Data(contentsOf: target) == Data("comic fixture\n".utf8), "HTTP chapter download")
        }
        #endif
        print("PASS: WebDAV address validation, URL composition and origin restrictions")
    }

    private static func checkNestedSearch() async throws {
        let root = URL(string: "https://example.org/dav/")!
        let search = DownloadSearch("353")
        func item(_ path: String) -> DAVItem {
            let url = URL(string: path, relativeTo: root)!.absoluteURL
            return DAVItem(url: url, name: url.lastPathComponent, folder: path.hasSuffix("/"), bytes: nil)
        }
        var cursor = DAVSearchCursor(root: root, entries: [item("a/"), item("a/"), item("b/"), item("c/"),
                                                           item("https://other.invalid/dav/")])
        var requests = [String]()
        func read(_ url: URL) async throws -> [DAVItem] {
            requests.append(url.path)
            switch url.lastPathComponent {
            case "a": return [item("a/353.cbz"), item("a/354.cbz"), item("a/inner/"), item("../353.cbz")]
            case "inner": return [item("a/inner/353.cbz")]
            case "b": throw ComicError.missingFile
            case "c": return [item("c/353/")]
            default: return []
            }
        }
        let first = try await cursor.next(matching: search, list: read)
        try require(first == [item("a/353.cbz")] && requests.count == 1 && cursor.hasMore, "One directory per step")
        var result = first
        while cursor.hasMore && requests.count < 8 {
            result += try await cursor.next(matching: search, list: read)
        }
        try require(result == [item("a/353.cbz"), item("a/inner/353.cbz"), item("c/353/")], "Nested matches retain URL identity")
        try require(!cursor.hasMore && cursor.scanned == 4 && cursor.skipped == 1 && requests.count == 5,
                    "Failure isolated and rejected external directories never requested")
        var retry = DAVSearchCursor(root: root, entries: [item("a/")])
        let blank = try await retry.next(matching: DownloadSearch(" "), list: read)
        try require(blank.isEmpty && retry.hasMore && requests.count == 5, "No scan for blank query")
        print("PASS: scoped incremental DAV search, same-name files, folders, errors and origin restrictions")
    }

    private static func checkImports() async throws {
        try require(ImportTarget.allCases.map(\.rawValue) == ["书库", "漫画", "音乐", "听书"], "Four import targets")
        try require(ImportTarget.destinations("BOOK.PDF") == [.books, .comics] &&
                    ImportTarget.destinations("001.cbz") == [.books, .comics] &&
                    ImportTarget.destinations("02.ZIP") == [.books, .comics] &&
                    ImportTarget.destinations("cover.JpG") == [.comics] &&
                    ImportTarget.destinations("book.EPUB") == [.books] &&
                    ImportTarget.destinations("music.mp3") == [.music, .listening] &&
                    ImportTarget.destinations("anything.exe").isEmpty, "File routing")
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let nested = root.appending(path: "album", directoryHint: .isDirectory)
        try fs.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: root) }
        for name in ["book.txt", "book.EPUB", ".hidden.txt", "01.MP3", "02.mp3", "01.zip", "other"] {
            try Data([1]).write(to: nested.appending(path: name))
        }
        try fs.createSymbolicLink(at: root.appending(path: "link.txt"), withDestinationURL: nested.appending(path: "book.txt"))
        try fs.createSymbolicLink(at: root.appending(path: "loop"), withDestinationURL: root)
        for (ext, expected) in [(Set(["txt", "epub"]), ["book.EPUB", "book.txt"]), (Set(["mp3"]), ["01.MP3", "02.mp3"])] {
            let alias = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            try fs.createSymbolicLink(at: alias, withDestinationURL: root)
            defer { try? fs.removeItem(at: alias) }
            for location in [root, alias] {
                let cursor = try ImportFolderCursor(location, extensions: ext)
                var names = [String]()
                while let page = try await cursor.next(limit: 1) {
                    try require(page.count <= 1, "Bounded batch")
                    names += page.map(\.lastPathComponent)
                }
                try require(names.sorted() == expected, "Folder filter expected \(expected), got \(names.sorted())")
            }
        }
        let dav = try DAVAddress.root("https://nas.example.com/dav/")
        let folder = DAVItem(url: dav.appendingPathComponent("mixed", isDirectory: true), name: "mixed", folder: true, bytes: nil)
        let album = DAVItem(url: folder.url.appendingPathComponent("album", isDirectory: true), name: "album", folder: true, bytes: nil)
        let song = DAVItem(url: album.url.appendingPathComponent("01.mp3"), name: "01.mp3", folder: false, bytes: 1)
        let book = DAVItem(url: folder.url.appendingPathComponent("book.PDF"), name: "book.PDF", folder: false, bytes: 1)
        let skip = DAVItem(url: folder.url.appendingPathComponent("skip.exe"), name: "skip.exe", folder: false, bytes: 1)
        let tmp = root.appendingPathComponent("staging", isDirectory: true)
        let stage = try await DownloadContents.stage(folder, under: dav, temporary: tmp, list: { directory in
            directory == folder.url ? [album, book, skip] : [song]
        }, fetch: { _, file in try Data([42]).write(to: file) })
        try require(stage.count == 2 && stage.targets == Set(ImportTarget.allCases), "Mixed folder, all import choices")
        try require(fs.fileExists(atPath: stage.directory.appendingPathComponent("mixed/album/01.mp3").path), "Keep directory structure")
        try require(!fs.fileExists(atPath: stage.directory.appendingPathComponent("mixed/skip.exe").path), "Skip unsupported file")
        try require(stage.bytes == 2, "Folder byte total")
        let base = stage.directory.appendingPathComponent(folder.name)
        let copy = DAVDownloadCopy(remotePath: folder.url.path, local: base, folder: true, modified: nil)
        try require(copy.contains(folder) && copy.contains(album) && copy.contains(song), "Downloaded nested files")
        try require(!copy.contains(skip), "A skipped child must not be marked downloaded")
        let localBook = base.appendingPathComponent(book.name)
        let single = DAVDownloadCopy(remotePath: book.url.path, local: localBook, folder: false, modified: .distantPast)
        var changed = book
        changed.modified = .distantFuture
        let other = DAVItem(url: album.url.appendingPathComponent(book.name), name: book.name, folder: false, bytes: 1)
        try require(single.contains(book) && !single.contains(other) && !single.contains(changed), "Path and modification time")
        let legacy = DAVDownloadCopy(remotePath: "", local: localBook, folder: false, modified: nil)
        let larger = DAVItem(url: book.url, name: book.name, folder: false, bytes: 2)
        try require(legacy.contains(book) && !legacy.contains(larger) && !legacy.contains(song), "Legacy name and size")
        try fs.removeItem(at: localBook)
        try require(!single.contains(book) && !legacy.contains(book) && !copy.contains(book), "Removed copy clears the badge")
        try fs.removeItem(at: stage.directory)
        let package = DAVItem(url: dav.appendingPathComponent("test.ipa"), name: "test.ipa", folder: false, bytes: 1)
        let file = try await DownloadContents.stage(package, under: dav, temporary: tmp, allowOtherFile: true,
            list: { _ in [] }, fetch: { _, file in try Data([42]).write(to: file) })
        try require(file.targets.isEmpty && file.bytes == 1, "Can download and share IPA without importing it")
        try fs.removeItem(at: file.directory)
        let xml = """
        <d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/test.ipa</d:href>
        <d:propstat><d:prop><d:getlastmodified>Mon, 14 Dec 2026 01:00:00 GMT</d:getlastmodified>
        <d:getcontentlength>11</d:getcontentlength></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
        </d:response></d:multistatus>
        """
        let entries = try DAVListing(parent: dav, root: dav).decode(Data(xml.utf8))
        try require(entries.count == 1 && entries.first?.modified != nil && entries.first?.bytes == 11, "WebDAV file date and size")
        for mode in 0...3 {
            var rejected = false
            do {
                _ = try await DownloadContents.stage(folder, under: dav, temporary: tmp, list: { _ in
                    switch mode {
                    case 0: return [book, album]
                    case 1: return [song] // not a direct child
                    case 2: return [book]
                    default: return [skip]
                    }
                }, fetch: { _, file in
                    if mode == 0 { throw CancellationError() }
                    try Data([1, 2]).write(to: file)
                })
            } catch { rejected = true }
            try require(rejected, "Reject cancelled, unscoped, truncated or unsupported downloads")
            try require(fs.enumerator(atPath: tmp.path)?.nextObject() == nil, "Failed download must leave no partial files")
        }
        print("PASS: four destinations, file and folder batches, mixed downloads, cancellation and incomplete-file cleanup")
    }

    @MainActor private static func checkPause() async throws {
        let first = DAVTransferControl(), second = DAVTransferControl()
        first.pause()
        first.pause()
        var passed = false
        let waiting = Task { try await first.checkpoint(); passed = true }
        try await second.checkpoint()
        try await Task.sleep(for: .milliseconds(30))
        try require(!passed && first.paused && !second.paused, "Independent transfer pauses")
        first.resume()
        first.resume()
        try await waiting.value
        try require(passed && !first.paused, "Resuming releases just one checkpoint")
        second.pause()
        let stopped = Task { try await second.checkpoint() }
        try await Task.sleep(for: .milliseconds(30))
        stopped.cancel()
        do {
            try await stopped.value
            try require(false, "Cancellation while paused")
        } catch is CancellationError {}
        print("PASS: independent pause, resume, cancellation while paused, WebDAV dates and non-library files")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: message, code: 1) }
    }

    private static func reject(_ input: () throws -> URL) throws {
        do {
            _ = try input()
        } catch ComicError.remote {
            return
        }
        try require(false, "Invalid URL accepted")
    }
}
