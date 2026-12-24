import Foundation
import ZIPFoundation

// Compile with Sources/EbookContent.swift and the app's ZIPFoundation 0.9.21 dependency.
@main
enum CheckEbookContent {
    static func main() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let txt = tmp.appendingPathComponent("海风.TXT")
        let original = "第一章 海风\r\n\r\n清晨风平浪静。\r\n\r\n第二章 远航\r\n\r\n准备起航。"
        for encoding in [String.Encoding.utf8, .utf16] {
            try original.write(to: txt, atomically: true, encoding: encoding)
            let book = try EbookContent.load(txt)
            precondition(book.title == "海风")
            precondition(book.chapters.map(\.title) == ["第一章 海风", "第二章 远航"])
            precondition(book.chapters[0].text.contains("风平浪静") && book.chapters[1].text.contains("起航"))
        }
        try Data([0xd6, 0xd0, 0xce, 0xc4]).write(to: txt)
        let gb = try EbookContent.load(txt)
        precondition(gb.chapters.first?.text == "中文")
        let longText = String(repeating: "🍃叶", count: 33000)
        try longText.write(to: txt, atomically: true, encoding: .utf8)
        let sections = try EbookContent.load(txt).chapters
        precondition(sections.count == 3 && sections.map(\.text).joined() == longText)
        precondition(sections.allSatisfy { $0.spinePath == nil })
        try "  \n\t".write(to: txt, atomically: true, encoding: .utf8)
        precondition((try? EbookContent.load(txt)) == nil)

        let url = tmp.appendingPathComponent("epub测试.epub")
        let container = #"<container><rootfiles><rootfile full-path="OEBPS/Content/book.opf"/></rootfiles></container>"#
        let opf = """
        <package xmlns:dc="http://purl.org/dc/elements/1.1/">
        <metadata><dc:title>岛与海</dc:title><dc:creator>海风</dc:creator></metadata>
        <manifest>
        <item id="b" href="../B.xhtml" media-type="application/xhtml+xml"/>
        <item id="a" href="./A%20one.xhtml#part1" media-type="application/xhtml+xml"/>
        <item id="c" href="cover.png" media-type="image/png" properties="cover-image"/>
        </manifest>
        <spine><itemref idref="a"/><itemref idref="b"/></spine>
        </package>
        """
        let xhtml = """
        <!DOCTYPE html><html><head><title>书名</title><style>隐藏样式</style></head>
        <body>
           <h1>海<em>岸</em></h1>
           <script>脚本</script>
           <img src="cover.png"/><img src="https://example.invalid/never.png"/>

           <p>晚风&nbsp;<span>吹拂</span><br/>渔火闪烁</p>
        </body></html>
        """
        func fixture(_ path: URL, _ package: String, _ chapter: String) throws {
            let zip = try Archive(url: path, accessMode: .create)
            func add(_ file: String, _ string: String) throws {
                let data = Data(string.utf8)
                try zip.addEntry(with: file, type: .file, uncompressedSize: Int64(data.count),
                                 compressionMethod: .deflate) { pos, size in
                    data.subdata(in: Int(pos)..<min(data.count, Int(pos) + size))
                }
            }
            try add("META-INF/container.xml", container)
            try add("OEBPS/Content/book.opf", package)
            try add("OEBPS/Content/A one.xhtml", chapter)
            try add("OEBPS/B.xhtml", "<html><head><title>远方</title></head><body><p>风平浪静</p></body></html>")
            try add("OEBPS/Content/cover.png", "cover bytes")
            try add("OEBPS/index.xhtml", #"<html><body><nav><a href="B.xhtml#sec">海浪</a></nav></body></html>"#)
            try add("OEBPS/index.ncx", #"<ncx><navMap><navPoint><navLabel><text>海浪</text></navLabel><content src="B.xhtml"/></navPoint></navMap></ncx>"#)
        }
        for ext in ["cbz", "zip"] {
            let file = tmp.appendingPathComponent("漫画." + ext)
            do {
                let zip = try Archive(url: file, accessMode: .create)
                let data = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
                for path in ["10.png", "2.png", "__MACOSX/thumb.png", ".private.png", "a.txt"] {
                    try zip.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { pos, size in
                        data.subdata(in: Int(pos)..<min(data.count, Int(pos) + size))
                    }
                }
            }
            let book = try EbookContent.load(file)
            precondition(book.imagesOnly && book.chapters.count == 2 && book.cover != nil)
            let dir = tmp.appendingPathComponent("gallery-cache")
            EbookReadingCache(directory: dir).store(book, source: file, digest: file.lastPathComponent)
            let reopened = try EbookReadingCache(directory: dir).open(file, digest: file.lastPathComponent)
            precondition(reopened.cover == nil && reopened.imagesOnly && reopened.pictures.map(\.path) == ["2.png", "10.png"])
            precondition(book.pictures.map(\.path) == ["2.png", "10.png"])
        }
        print("PASS: CBZ and ZIP book covers, natural image order and hidden files")
        try fixture(url, opf, xhtml)
        let epub = try EbookContent.load(url)
        let checked = String(decoding: EbookContent.offlineChapter(Data(xhtml.utf8)), as: UTF8.self)
        precondition(checked.contains("<head><meta http-equiv=\"Content-Security-Policy\""))
        precondition(checked.contains("default-src 'none'") && checked.contains("img-src readium: data:"))
        precondition(checked.contains("<title>书名</title><style>隐藏样式</style>"))
        let commented = "<?xml version=\"1.0\"?>\n<!-- <head> -->\n<html lang=\"zh\"><HEAD id=\"main\"><title>书</title></HEAD></html>"
        let protected = String(decoding: EbookContent.offlineChapter(Data(commented.utf8)), as: UTF8.self)
        precondition(protected.contains("<HEAD id=\"main\"><meta http-equiv="))
        precondition(EbookContent.offlineChapter(Data("<html><body>原生排版</body></html>".utf8)).isEmpty)
        precondition(epub.richEPUB == true)
        precondition(!EPUBLayoutChoice.automatic.usesPublisher(supported: true, rich: false))
        precondition(EPUBLayoutChoice.automatic.usesPublisher(supported: true, rich: true))
        precondition(!EPUBLayoutChoice.native.usesPublisher(supported: true, rich: true))
        precondition(EPUBLayoutChoice.publisher.usesPublisher(supported: true, rich: false))
        precondition(!EPUBLayoutChoice.publisher.usesPublisher(supported: false, rich: true))
        let samples: [(String, Bool)] = [
            ("<p>第一章 故事开始</p>", false), ("<img src='cover.png'/>", false),
            ("<ruby>风<rt>feng</rt></ruby>", true), ("<table><tr><td>海</td></tr></table>", true),
            ("<p style='writing-mode: vertical-rl'>风</p>", true),
            ("<p>风<img src='cover.png'/></p>", true),
            ("<style>p { writing-mode: vert<![CDATA[ical-rl]]> }</style><p>风</p>", true),
            ("<p>style, @font-face, vertical-rl 都是这里的正文。</p>", false)
        ]
        for (i, sample) in samples.enumerated() {
            let file = tmp.appendingPathComponent("sample-\(i).epub")
            try fixture(file, opf, "<html><head><title>风</title></head><body>\(sample.0)</body></html>")
            let parsed = try EbookContent.load(file)
            precondition(parsed.supportsPublisherLayout && parsed.richEPUB == sample.1)
            let cache = EbookReadingCache(directory: tmp.appendingPathComponent("samples"))
            cache.store(parsed, source: file, digest: file.lastPathComponent)
            cache.discardMemory()
            let cold = try cache.open(file, digest: file.lastPathComponent)
            precondition(cold.richEPUB == sample.1 && cold.chapters.map(\.text) == parsed.chapters.map(\.text))
        }
        print("PASS: EPUB automatic layout, overrides, standalone cover, ruby, table, vertical text, inline art, cold cache")
        precondition(epub.title == "岛与海" && epub.author == "海风")
        precondition(epub.pictures.count == 1 && epub.pictures[0].chapter == 0)
        precondition(epub.pictures[0].path == "OEBPS/Content/cover.png" && !epub.imagesOnly)
        precondition(epub.cover == Data("cover bytes".utf8))
        precondition(epub.chapters.map(\.title) == ["海岸", "远方"])
        precondition(epub.chapters[0].text == "海岸\n晚风 吹拂\n渔火闪烁")
        precondition(epub.chapters.map(\.spinePath) == ["OEBPS/Content/A one.xhtml", "OEBPS/B.xhtml"])

        do {
            let fs = FileManager.default
            let dir = tmp.appendingPathComponent("parsed")
            let cache = EbookReadingCache(directory: dir)
            let staged = tmp.appendingPathComponent("staged.epub")
            let saved = tmp.appendingPathComponent("saved.epub")
            try fs.copyItem(at: url, to: staged)
            var legacy = epub
            legacy.richEPUB = nil
            cache.store(legacy, source: staged, digest: "legacy")
            let oldCache = EbookReadingCache(directory: dir)
            let migrated = try oldCache.open(staged, digest: "legacy")
            // A rebuild would restore the cover and a non-nil classification.
            precondition(migrated.cover == nil && migrated.richEPUB == nil)
            precondition(migrated.chapters.map(\.text) == epub.chapters.map(\.text))
            precondition(migrated.chapters.map(\.spineUTF16Start) == epub.chapters.map(\.spineUTF16Start))
            let changed = tmp.appendingPathComponent("changed.epub")
            try Data("invalid".utf8).write(to: changed)
            precondition((try? oldCache.open(changed, digest: "legacy")) == nil)
            oldCache.remove(digest: "legacy")
            print("PASS: pre-classification EPUB cache reuse, offsets and changed-source rejection")
            cache.store(epub, source: staged, digest: "fixture")
            try fs.moveItem(at: staged, to: saved)
            let reopened = EbookReadingCache(directory: dir)
            let content = try reopened.open(saved, digest: "fixture")
            precondition(content.cover == nil && content.chapters.map(\.text) == epub.chapters.map(\.text))
            precondition(content.pictures.first?.path == epub.pictures.first?.path)
            let file = try fs.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first!
            try Data("truncated".utf8).write(to: file)
            try original.write(to: txt, atomically: true, encoding: .utf8)
            let other = try reopened.open(txt, digest: "other")
            precondition(!other.chapters.isEmpty)
            let hit = try reopened.open(saved, digest: "fixture")
            precondition(hit.cover == nil && hit.chapters.map(\.text) == epub.chapters.map(\.text))
            let rebuilt = try EbookReadingCache(directory: dir).open(saved, digest: "fixture")
            precondition(rebuilt.cover == epub.cover && rebuilt.chapters.map(\.title) == epub.chapters.map(\.title))
            try fs.removeItem(at: saved)
            precondition((try? reopened.open(saved, digest: "fixture")) == nil)
            reopened.remove(digest: "fixture")
            precondition(!fs.fileExists(atPath: file.path))
            print("PASS: staged book cache, cold reopen, corrupt cache rebuild and missing book")
        }

        // Split one resource on a newline. Both the discarded whitespace and
        // the surrogate pairs before the break must count toward the offset.
        let split = tmp.appendingPathComponent("split.epub")
        let first = String(repeating: "🍃", count: 31000)
        let tail = String(repeating: "叶", count: 2000)
        let untrimmed = "  " + first + "\n   " + tail + "\n"
        try fixture(split, opf, "<html><body><pre>\(untrimmed)</pre></body></html>")
        let splits = try EbookContent.load(split).chapters
        precondition(splits.map(\.text) == [first, tail, "风平浪静"])
        precondition(splits.map(\.spinePath) == ["OEBPS/Content/A one.xhtml", "OEBPS/Content/A one.xhtml", "OEBPS/B.xhtml"])
        precondition(splits.map(\.spineUTF16Start) == [2, 2 + first.utf16.count + 4, 0])
        precondition(splits[0].spineUTF16Length == untrimmed.utf16.count)
        precondition(splits[1].spineUTF16Length == untrimmed.utf16.count)
        let tocItems = [
            #"<item id="nav" href="../index.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#,
            #"<item id="ncx" href="../index.ncx" media-type="application/x-dtbncx+xml"/>"#
        ]
        for (index, item) in tocItems.enumerated() {
            let publication = tmp.appendingPathComponent("titles-\(index).epub")
            try fixture(publication, opf.replacingOccurrences(of: "</manifest>", with: item + "</manifest>"), xhtml)
            let chapters = try EbookContent.load(publication).chapters
            precondition(chapters[1].title == "海浪")
        }
        let volume = tmp.appendingPathComponent("volume.epub")
        try fixture(volume, opf, "<html><body><h1>第一卷</h1> \n <div>海上的灯塔</div></body></html>")
        let volumePage = try EbookContent.load(volume).chapters[0]
        precondition(volumePage.volume?.number == "第一卷" && volumePage.volume?.name == "海上的灯塔")
        let illustratedChapter = EbookChapter(title: "第一章 归航", text: "\u{FFFC}\n第一章\n归航\n黄昏时分，轮船鸣笛。", isEPUB: true)
        precondition(illustratedChapter.headingLines == ["第一章", "归航"])
        precondition(illustratedChapter.volume == nil)
        print("PASS EPUB whitespace, volume page and illustrated headings")
        let list = tmp.appendingPathComponent("footnote.epub")
        try fixture(list, opf, #"<html><head><title>注释</title></head><body><p>开头</p><ol><li id="note">版权说明</ol><p>结束</p></body></html>"#)
        let recovered = try EbookContent.load(list)
        precondition(!recovered.supportsPublisherLayout)
        let restored = recovered.chapters.map(\.text).joined()
        precondition(restored.components(separatedBy: "版权说明").count == 2 && restored.contains("结束"))
        print("PASS: missing final list item end tag, intact footnote and subsequent text")
        let bad = tmp.appendingPathComponent("broken.epub")
        try fixture(bad, opf, "<!DOCTYPE html [<!ENTITY x 'hidden'>]><html><body>&x;</body></html>")
        precondition((try? EbookContent.load(bad)) == nil)
        let external = tmp.appendingPathComponent("remote.epub")
        try fixture(external, opf.replacingOccurrences(of: "../B.xhtml", with: "https://example.invalid/ch.xhtml"), xhtml)
        precondition((try? EbookContent.load(external)) == nil)
        // Three records: header, text and an embedded illustration. The second
        // case uses PalmDOC back references, with a literal image tag suffix.
        func pocket(_ ext: String, packed: Bool, locked: Bool = false) throws -> URL {
            let file = tmp.appendingPathComponent(UUID().uuidString + "." + ext)
            var raw = Data(repeating: 0, count: 104 + 248)
            func put(_ offset: Int, _ value: Int, _ size: Int = 4) {
                for j in 0..<size { raw[offset+j] = UInt8(truncatingIfNeeded: value >> ((size-j-1)*8)) }
            }
            raw.replaceSubrange(60..<68, with: "BOOKMOBI".utf8)
            put(76, 3, 2)
            let tag = "<img recindex=\"1\"/>"
            let plain = "ABCABC" + tag
            let stream = packed ? Data([65,66,67,128,24]) + Data(tag.utf8) : Data(plain.utf8)
            put(78,104); put(86,raw.count); put(94,raw.count + stream.count)
            put(104,packed ? 2 : 1,2); put(108,plain.utf8.count); put(112,1,2); put(116,locked ? 1 : 0,2)
            raw.replaceSubrange(120..<124, with: "MOBI".utf8)
            put(124,232); put(132,65001); put(140,6); put(212,2)
            raw.append(stream)
            raw.append(contentsOf: [0xff,0xd8,0xff,1,2,3,4,5,6])
            try raw.write(to: file)
            return file
        }
        for ext in ["mobi", "azw"] {
            let file = try pocket(ext, packed: ext == "azw")
            let book = try EbookContent.load(file)
            precondition(book.chapters.first?.text == "ABCABC" && book.pictures.first?.path == "2")
            let protectedFile = try pocket(ext, packed: false, locked: true)
            precondition((try? EbookContent.load(protectedFile)) == nil)
        }
        let illustrated = tmp.appendingPathComponent("images.epub")
        let justOne = opf.replacingOccurrences(of: "<itemref idref=\"b\"/>", with: "")
        try fixture(illustrated, justOne, #"<html xmlns:xlink="http://www.w3.org/1999/xlink"><body><svg><image xlink:href="cover.png"/></svg></body></html>"#)
        let pictureBook = try EbookContent.load(illustrated)
        precondition(pictureBook.imagesOnly && pictureBook.pictures.count == 1)
        print("PASS: uncompressed MOBI, PalmDOC AZW, protected file rejection, EPUB image-only SVG references")
        print("PASS TXT encodings, chapter layout, EPUB order, NCX/nav, text, metadata, cover and malformed input")
    }
}
