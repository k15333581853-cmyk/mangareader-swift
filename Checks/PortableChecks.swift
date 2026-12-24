import Foundation
import ZIPFoundation

@main
enum PortableChecks {
    static func main() async throws {
        try checkDAV()
        try checkArchive()
        try await checkDanmaku()
        try checkReading()
        print("PASS: WebDAV containment and ordering, CBZ page extraction, resume and spread navigation")
    }

    static func assert(_ result: Bool, _ message: String) throws {
        if !result { throw NSError(domain: message, code: 1) }
    }

    static func checkDAV() throws {
        let root = try DAVAddress.root("https://library.example/dav")
        try assert(root.absoluteString == "https://library.example/dav/", "Normalize the root")
        try assert(!DAVAddress.permits(URL(string: "https://library.example/dav-other/a.cbz")!, under: root), "Prefix siblings are outside")
        try assert(!DAVAddress.permits(URL(string: "https://library.example/dav/%2Fprivate.cbz")!, under: root), "Encoded path separators are outside")
        try assert(!DAVAddress.permits(URL(string: "https://other.example/dav/a.cbz")!, under: root), "Other origins are outside")
        let collection = "<d:resourcetype><d:collection/></d:resourcetype>"
        let file = "<d:resourcetype/><d:getcontentlength>10</d:getcontentlength>"
        let paths = [
            ("/dav/", collection, 200),
            ("/dav/manga/", collection, 200),
            ("/dav/%E7%AC%AC10%E8%AF%9D.cbz", file, 200),
            ("/dav/%E7%AC%AC2%E8%AF%9D.cbz", file, 200),
            ("/dav/manga/secret.cbz", file, 200),
            ("/dav/forbidden.cbz", file, 403),
            ("https://example.com/dav/external.cbz", file, 200)
        ]
        let listing = try DAVListing(parent: root, root: root).decode(xml(paths))
        try assert(listing.map(\.name) == ["manga", "第2话.cbz", "第10话.cbz"], "Only allowed direct children, in numeric order: \(listing)")
        try assert(listing.last?.bytes == 10, "Read byte count only from successful properties")
        let tooMany = (0...(DAVListing.maximum + 1)).map { ("/dav/\($0).cbz", file, 200) }
        do {
            _ = try DAVListing(parent: root, root: root).decode(xml(tooMany))
            try assert(false, "An oversized listing must surface an error")
        } catch ComicError.remote { }
    }

    static func xml(_ paths: [(String, String, Int)]) -> Data {
        Data(("<d:multistatus xmlns:d=\"DAV:\">" + paths.map { path, prop, status in
            "<d:response><d:href>\(path)</d:href><d:propstat><d:prop>\(prop)</d:prop><d:status>HTTP/1.1 \(status) Test</d:status></d:propstat></d:response>"
        }.joined() + "</d:multistatus>").utf8)
    }

    static func checkArchive() throws {
        let location = FileManager.default.temporaryDirectory.appending(path: "Check-" + UUID().uuidString + ".cbz")
        defer { try? FileManager.default.removeItem(at: location) }
        let zip = try Archive(url: location, accessMode: .create)
        for path in ["第2话/10.png", "第2话/2.png", "第2话/1.png", "cover.png", "__MACOSX/side.png", "../outside.png"] {
            let payload = Data(path.utf8)
            try zip.addEntry(with: path, type: .file, uncompressedSize: Int64(payload.count),
                             compressionMethod: .deflate) { position, count in
                payload.subdata(in: Int(position)..<(Int(position) + count))
            }
        }
        let stored = Data(repeating: 0x5a, count: 300_001)
        try zip.addEntry(with: "stored.jpg", type: .file, uncompressedSize: Int64(stored.count),
                         compressionMethod: .none) { offset, size in
            stored.subdata(in: Int(offset)..<(Int(offset) + size))
        }
        let archive = try Archive(url: location, accessMode: .read)
        guard let raw = archive["stored.jpg"] else { throw ComicError.invalidArchive }
        try assert(archive.mappedStoredBytes(raw, limit: stored.count - 1) == nil, "Respect the extraction limit")
        try assert(archive.mappedStoredBytes(raw, limit: stored.count) == stored, "Map unaligned stored entry")
        let reading = try ComicArchive(url: location)
        try assert(try reading.read(ComicPage(id: "stored.jpg", label: "")) == stored, "Mapped page passes CRC")
        try assert(reading.pages.filter { $0.id != "stored.jpg" }.map(\.label) == ["1.png", "2.png", "10.png"], "Read only comic pages and sort naturally")
        try assert(reading.cover?.label == "cover.png", "Find independent cover")
        let actual = try reading.read(reading.pages.first { $0.label == "2.png" }!)
        try assert(actual == Data("第2话/2.png".utf8), "Target ZIP entry extracts and passes CRC")
    }

    static func checkDanmaku() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appending(path: "sample.json")
        let a = UUID(), b = UUID(), c = UUID()
        let store = ComicDanmaku(root: root)
        let title = "第404话 王也重回武当山"
        try Data(#"{"第404话 王也重回武当山":"419"}"#.utf8).write(to: root.appending(path: "index.json"))
        try Data(#"{"1":["legacy"]}"#.utf8).write(to: root.appending(path: "419.json"))
        try assert(await store.binding(in: [a, b]) == nil, "Unattributed legacy data is never picked")
        let json = #"{"format":"manga-danmaku","version":1,"comic":"一人之下","chapters":{"第404话 王也重回武当山":{"1":["A"],"2":["B"]},"第405话":{"1":["C"]}}}"#
        try Data(json.utf8).write(to: input)
        let package = try await DanmakuPackage.load(input)
        try assert(package.comic == "一人之下" && package.chapters.count == 2 && package.lineCount == 3 &&
                   package.pageCount == 3, "JSON preview")
        try assert(await store.binding(in: [a]) == nil, "Preview has no side effects")
        try await store.install(package, for: a)
        let row = #"{"chapter":419,"title":"404 王也重回武当山","page":1,"pageCount":18,"rows":[{"text":"new"}]}"#
        try Data(row.utf8).write(to: input)
        try await store.install(DanmakuPackage.load(input), for: a)
        try assert(try await store.comments(for: a, chapter: title, page: "001.png") == ["new"], "Replace page")
        try assert(try await store.comments(for: a, chapter: "0419 404 王也重回武当山", page: "002.png") == ["B"], "Keep sibling and alias")
        try assert(try await store.comments(for: a, chapter: "第419话 王也重回武当山", page: "001.png").isEmpty, "Sequence is not printed number")
        try assert(try await store.comments(for: b, chapter: title, page: "001.png").isEmpty, "Same chapter in unbound work")
        let archive = root.appending(path: "另一部.弹幕.zip")
        let zip = try Archive(url: archive, accessMode: .create)
        for (path, text) in [("index.json", #"{"第404话 王也重回武当山":"419"}"#), ("chapters/419.json", #"{"1":["other"]}"#)] {
            let bytes = Data(text.utf8)
            try zip.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count)) { offset, count in
                bytes.subdata(in: Int(offset)..<(Int(offset) + count))
            }
        }
        try await store.install(DanmakuPackage.load(archive), for: b)
        let reopened = ComicDanmaku(root: root)
        try assert(await reopened.binding(in: [c, a]) == a, "Nested volume uses its bound parent")
        try assert(await reopened.binding(in: [b, a]) == b, "Explicit child takes priority")
        try assert(try await reopened.comments(for: b, chapter: title, page: "1.jpg") == ["other"], "ZIP import")
        try assert(try await reopened.comments(for: a, chapter: title, page: "1.jpg") == ["new"], "Separate cached work")
        try assert(try await reopened.comments(for: b, chapter: title, page: "2.jpg").isEmpty, "Do not borrow a missing page")
        for invalid in [#"{"theme":"dark"}"#, #"{"page":1,"rows":[{"text":"X"}]}"#,
                        json.replacingOccurrences(of: "manga-danmaku", with: "config"),
                        json.replacingOccurrences(of: "version\":1", with: "version\":2"),
                        json.replacingOccurrences(of: "\"2\"", with: "\"0\""),
                        json.replacingOccurrences(of: "[\"B\"]", with: "[123]")] {
            try Data(invalid.utf8).write(to: input)
            if (try? await DanmakuPackage.load(input)) != nil { throw ComicError.remote("Accepted invalid JSON") }
        }
        print("PASS: JSON and ZIP preview, scoped bindings, per-page merge, copied names, old data and malformed JSON")
    }

    static func checkReading() throws {
        try assert(ReadingStyle.spreads.visiblePages(at: 0, count: 4, wide: true) == [0], "Single cover")
        try assert(ReadingStyle.spreads.visiblePages(at: 2, count: 4, wide: true) == [1, 2], "Stable logical spread")
        try assert(ReadingStyle.spreads.visiblePages(at: 3, count: 4, wide: true) == [3], "Final unpaired page")
        try assert(ReadingStyle.spreads.visiblePages(at: 2, count: 4, wide: false) == [2], "Portrait logical page")
        let record = ReadingRecord(key: "12.webp", page: 11, fraction: 0.63, style: .vertical)
        let restored = try JSONDecoder().decode(ReadingRecord.self, from: JSONEncoder().encode(record))
        try assert(restored.key == record.key && restored.page == record.page && restored.fraction == record.fraction, "Resume coordinates round trip")
    }
}
