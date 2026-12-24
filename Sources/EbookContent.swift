import Foundation
import CoreFoundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import ZIPFoundation
#if canImport(UIKit)
import ImageIO
import UIKit
#endif

struct EbookChapter: Sendable, Codable {
    let title: String
    let text: String
    // One marker per embedded illustration. TextKit, bookmarks, search and
    // narration all use the same UTF-16 offsets, including those markers.
    var artwork: [Data] = []
    var isEPUB = false
    // ZIP-root-relative, percent-decoded resource path. Offsets address the old
    // reader's extracted text (including attachment markers), in UTF-16 units.
    var spinePath: String? = nil
    var spineUTF16Start = 0
    var spineUTF16Length = 0

    var volume: (number: String, name: String)? {
        guard isEPUB, text.utf8.count < 128, artwork.isEmpty else { return nil }
        let normalized = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let match = normalized.range(of: #"^第[零〇一二三四五六七八九十百千万两0-9０-９]+卷"#, options: .regularExpression) else { return nil }
        let name = normalized[match.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= 14, !name.contains("。"), !name.contains("，"), !name.contains("章") else { return nil }
        return (String(normalized[match]), name)
    }

    var headingLines: [String] {
        let lines = text.prefix(150).split(separator: "\n").prefix(5)
            .filter { $0 != "\u{FFFC}" }.prefix(2).map(String.init)
        guard let first = lines.first, first.count <= 54 else { return [] }
        let number = first.range(of: #"^第[零〇一二三四五六七八九十百千万两0-9０-９]+[章回篇卷节部]"#, options: .regularExpression)
        guard first == title || number != nil else { return [] }
        if isEPUB, number?.upperBound == first.endIndex, lines.count > 1, lines[1].count <= 20,
           lines[1].rangeOfCharacter(from: .punctuationCharacters) == nil { return lines }
        return [first]
    }
}

struct EbookPicture: Sendable, Codable {
    let path: String
    var chapter: Int
}

enum EPUBLayoutChoice: String {
    case automatic, native, publisher

    func usesPublisher(supported: Bool, rich: Bool) -> Bool {
        supported && (self == .publisher || (self == .automatic && rich))
    }
}

struct EbookContent: Sendable, Codable {
    let title: String
    let author: String
    var cover: Data?
    let chapters: [EbookChapter]
    var pictures: [EbookPicture] = []
    var imagesOnly = false
    var supportsPublisherLayout = false
    // nil identifies pre-classification cache entries. Do not infer that a
    // text-only extract preserves ruby, tables or vertical composition.
    var richEPUB: Bool? = nil
    var characters = 0

    /// Parse a local copy on a worker task. No archive paths are written to disk.
    static func load(_ url: URL) throws -> EbookContent {
        try Task.checkCancellation()
        guard url.isFileURL else { throw BookParseError.format }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let title = url.deletingPathExtension().lastPathComponent
        switch url.pathExtension.lowercased() {
        case "txt":
            guard size <= 32 << 20 else { throw BookParseError.limit }
            let text = try decode(Data(contentsOf: url, options: .mappedIfSafe), legacy: true)
            var sections = BookSections()
            try sections.appendText(text)
            return try sections.result(title: title)
        case "mobi", "azw":
            guard size <= 256 << 20 else { throw BookParseError.limit }
            return try MobipocketBook(url: url).read(fallback: title)
        case "cbz", "zip":
            guard size <= 1024 << 20 else { throw BookParseError.limit }
            return try EPUBBook(url).imageBook(title: title)
        case "epub":
            guard size <= 256 << 20 else { throw BookParseError.limit }
            do { return try EPUBBook(url).read(fallback: title) }
            catch is CancellationError { throw CancellationError() }
            catch let issue as BookParseError { throw issue }
            catch { throw BookParseError.archive }
        default:
            throw BookParseError.format
        }
    }

    // Insert the policy before publisher content. Only accept a conventional
    // XHTML prologue so a commented-out head cannot receive the policy. Other
    // documents are still readable through the native text renderer.
    static func chapterHead(_ source: String) -> Range<String.Index>? {
        let pattern = #"(?is)\A(?:\s+|<\?xml\s+[^>]*\?>|<!DOCTYPE\s+html[^>]*>|<!--.*?-->)*+<html\b[^>]*>\s*(?:<!--.*?-->\s*)*+<head(?:\s[^>]*)?>"#
        let end = source.index(source.startIndex, offsetBy: 16384, limitedBy: source.endIndex) ?? source.endIndex
        return source.range(of: pattern, options: .regularExpression, range: source.startIndex..<end)
    }

    static func offlineChapter(_ data: Data) -> Data {
        guard var doc = try? decode(data), let head = chapterHead(doc) else { return Data() }
        let policy = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline' readium:; img-src readium: data:; font-src readium: data:; media-src readium: data:; base-uri 'none'; form-action 'none'"/>"#
        doc.insert(contentsOf: policy, at: head.upperBound)
        if doc.hasPrefix("<?xml "), let end = doc.range(of: "?>") { doc.removeSubrange(doc.startIndex..<end.upperBound) }
        return Data(doc.utf8)
    }

    fileprivate static func decode(_ data: Data, legacy: Bool = false) throws -> String {
        let text: String?
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            text = String(data: data, encoding: .utf16)
        } else if let utf8 = String(data: data, encoding: .utf8) {
            text = utf8
        } else if legacy {
            let gb = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(gb)))
        } else { text = nil }
        guard let text, !text.utf8.contains(0) else { throw BookParseError.encoding }
        return text.hasPrefix("\u{feff}") ? String(text.dropFirst()) : text
    }
}

// Only the immutable, parsed contents are reusable. Layout, reading progress,
// bookmarks, search state and the navigator always come from the current session.
final class EbookReadingCache: @unchecked Sendable {
    static let shared = EbookReadingCache(directory: (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory).appendingPathComponent("ParsedBooks-v1"))

    private struct Entry: Codable {
        let digest: String
        let size: Int
        let modified: Date
        let content: EbookContent
    }
    private final class Box {
        let entry: Entry
        init(_ entry: Entry) { self.entry = entry }
    }

    private let directory: URL
    private let memory = NSCache<NSString, Box>()
    private let maxBytes = 80 << 20

    init(directory: URL) {
        self.directory = directory
        memory.countLimit = 3
        memory.totalCostLimit = 64 << 20
    }

    // The store names its private, immutable copies by UUID. Key by the existing
    // SHA-256 from import so the entry survives the staging file's rename.
    private func file(_ digest: String) -> URL {
        directory.appendingPathComponent(Data(digest.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_") + ".json")
    }

    func discardMemory() { memory.removeAllObjects() }

    func remove(digest: String) {
        memory.removeObject(forKey: digest as NSString)
        try? FileManager.default.removeItem(at: file(digest))
    }

    func store(_ parsed: EbookContent, source: URL, digest: String) {
        guard !Task.isCancelled, !parsed.chapters.isEmpty,
              let attributes = try? URL(fileURLWithPath: source.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = attributes.fileSize, let modified = attributes.contentModificationDate else { return }
        var text = parsed
        text.cover = nil // The shelf owns its thumbnail.
        let entry = Entry(digest: digest, size: size, modified: modified, content: text)
        guard let data = try? JSONEncoder().encode(entry), data.count <= maxBytes, !Task.isCancelled else { return }
        memory.setObject(Box(entry), forKey: digest as NSString, cost: data.count)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file(digest), options: .atomic)
        } catch { /* Caches may be unavailable. The private book is still authoritative. */ }
    }

    func open(_ source: URL, digest: String) throws -> EbookContent {
        try Task.checkCancellation()
        let values = try URL(fileURLWithPath: source.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
        guard values.isRegularFile == true else { throw BookParseError.format }
        // Older caches have the same chapters and UTF-16 coordinates. A missing
        // layout hint is not a reason to unzip an entire imported book again.
        func matches(_ entry: Entry) -> Bool {
            entry.digest == digest && entry.size == values.fileSize && entry.modified == values.contentModificationDate
                && !entry.content.chapters.isEmpty && entry.content.chapters.count <= 20000
                && (!entry.content.imagesOnly || !entry.content.pictures.isEmpty)
        }
        if let box = memory.object(forKey: digest as NSString), matches(box.entry) { return box.entry.content }
        let url = file(digest)
        if let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0, bytes <= maxBytes,
           let data = try? Data(contentsOf: url, options: .mappedIfSafe),
           let entry = try? JSONDecoder().decode(Entry.self, from: data), matches(entry) {
            try Task.checkCancellation()
            memory.setObject(Box(entry), forKey: digest as NSString, cost: bytes)
            return entry.content
        }
        let parsed = try EbookContent.load(source)
        try Task.checkCancellation()
        store(parsed, source: source, digest: digest)
        return parsed
    }
}

private enum BookParseError: LocalizedError {
    case format, limit, archive, encoding, empty, xml, locked, mobi
    case chapter(String)
    var errorDescription: String? {
        switch self {
        case .format: return "请选择 TXT、EPUB、MOBI 或 AZW 文件。"
        case .mobi: return "无法解析此版本的 MOBI 或 AZW，请使用未加密的 PalmDOC 版本。"
        case .locked: return "这本书已加密，无法打开。"
        case .limit: return "这本书或其中的章节过大，无法安全打开。"
        case .archive: return "EPUB 不完整、已加密或无法解压，请检查原文件。"
        case .encoding: return "文字编码无法识别，请将文件转换为 UTF-8 后重试。"
        case .empty: return "没有可读文字。纯图片书籍请使用漫画阅读器支持的格式。"
        case .chapter(let file): return "EPUB 章节「\(file)」的正文格式不正确，请检查该文件。"
        case .xml: return "EPUB 的目录或正文格式不正确，请检查是否为未加密的 EPUB。"
        }
    }
}

private struct BookSections {
    private var chapters: [EbookChapter] = []
    private var total = 0
    private var characterCount = 0
    var count: Int { chapters.count }

    mutating func appendText(_ text: String) throws {
        let heading = try NSRegularExpression(
            pattern: #"^(?:第\s*[0-9０-９零〇一二三四五六七八九十百千万两壹贰叁肆伍陆柒捌玖拾佰仟]+\s*[章节回卷部篇集話话]|(?:序章|序言|楔子|引子|前言|尾声|终章|后记|番外)(?:$|[\s：:·一二三四五六七八九十0-9])|chapter\s+(?:[0-9]+|[ivxlcdm]+)\b)"#,
            options: .caseInsensitive)
        var name = "正文"
        var body = ""
        // String's newline predicate also handles CRLF, CR and Unicode paragraph separators.
        var start = text.startIndex
        while start < text.endIndex {
            try Task.checkCancellation()
            let end = text[start...].firstIndex(where: \.isNewline) ?? text.endIndex
            let line = text[start..<end]
            if line.utf8.count <= 300 {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if heading.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil {
                    try append(body, title: name)
                    name = trimmed
                    body = ""
                }
            }
            body.append(contentsOf: line)
            body.append("\n")
            if end == text.endIndex { break }
            start = text.index(after: end)
        }
        try append(body, title: name)
    }

    mutating func append(_ text: String, title: String, artwork: [Data] = [], spinePath: String? = nil) throws {
        var remainingArt = artwork[...]
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        total += body.utf8.count
        guard total <= 48 << 20 else { throw BookParseError.limit }
        let base = title.isEmpty ? "第 \(chapters.count + 1) 章" : String(title.prefix(100))
        let visible = CharacterSet.whitespacesAndNewlines.inverted
        let spineLength = spinePath == nil ? 0 : text.utf16.count
        var spineOffset = spinePath == nil ? 0 : (text as NSString).rangeOfCharacter(from: visible).location
        var rest = body[...]
        var part = 1
        // Bound individual layout operations for TXT without chapter titles and single-file EPUBs.
        while !rest.isEmpty {
            try Task.checkCancellation()
            guard chapters.count < 20000 else { throw BookParseError.limit }
            var cut = rest.index(rest.startIndex, offsetBy: 32000, limitedBy: rest.endIndex) ?? rest.endIndex
            if cut < rest.endIndex {
                let tail = rest[..<cut].suffix(4000)
                if let br = tail.lastIndex(where: \.isNewline) { cut = rest.index(after: br) }
            }
            let chunk = String(rest[..<cut])
            let section = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            if !section.isEmpty {
                characterCount += section.count
                let n = remainingArt.isEmpty ? 0 : section.unicodeScalars.reduce(0) { $0 + ($1 == "\u{FFFC}" ? 1 : 0) }
                let leading = spinePath == nil ? 0 : (chunk as NSString).rangeOfCharacter(from: visible).location
                chapters.append(EbookChapter(title: part == 1 ? base : "\(base)（\(part)）", text: section,
                                             artwork: Array(remainingArt.prefix(n)), isEPUB: spinePath != nil,
                                             spinePath: spinePath, spineUTF16Start: spineOffset + leading,
                                             spineUTF16Length: spineLength))
                remainingArt = remainingArt.dropFirst(n)
                part += 1
            }
            if spinePath != nil { spineOffset += chunk.utf16.count }
            rest = rest[cut...]
        }
    }

    func result(title: String, author: String = "", cover: Data? = nil) throws -> EbookContent {
        guard !chapters.isEmpty else { throw BookParseError.empty }
        return EbookContent(title: title, author: author, cover: cover, chapters: chapters, characters: characterCount)
    }
}

private final class EPUBBook {
    private let zip: Archive
    private var files: [String: Entry] = [:]
    private var remaining = 96 << 20

    init(_ url: URL) throws {
        zip = try Archive(url: url, accessMode: .read)
        for (i, entry) in zip.enumerated() {
            try Task.checkCancellation()
            guard i < 30000 else { throw BookParseError.limit }
            guard entry.type == .file else { continue }
            let path = entry.path
            guard path.utf8.count <= 2048, files[path] == nil else { throw BookParseError.archive }
            files[path] = entry
        }
    }

    // Reuse the checked ZIP index and lazy page decoder. Do not extract an
    // entire comic or keep every page in memory when adding it to Books.
    func imageBook(title: String) throws -> EbookContent {
        let paths = files.keys.filter { path in
            !path.hasPrefix("/") && !path.contains("\\") &&
            path.split(separator: "/").allSatisfy { !$0.hasPrefix(".") && $0 != "__MACOSX" } &&
            ["jpg", "jpeg", "png", "webp", "heic"].contains((path as NSString).pathExtension.lowercased())
        }.sorted {
            let order = $0.localizedStandardCompare($1)
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
        guard let first = paths.first else { throw BookParseError.empty }
        let cover = try imageData(first)
        #if canImport(UIKit)
        guard let image = CGImageSourceCreateWithData(cover as CFData, nil),
              CGImageSourceGetCount(image) > 0 else { throw BookParseError.archive }
        #endif
        return EbookContent(title: title, author: "", cover: cover,
            chapters: paths.indices.map { EbookChapter(title: "第 \($0 + 1) 页", text: "") },
            pictures: paths.enumerated().map { EbookPicture(path: $0.element, chapter: $0.offset) },
            imagesOnly: true)
    }

    func imageData(_ path: String) throws -> Data {
        remaining = 24 << 20
        return try bytes(path, limit: remaining)
    }

    private func bytes(_ path: String, limit: Int) throws -> Data {
        try Task.checkCancellation()
        guard let entry = files[path] else { throw BookParseError.archive }
        let bound = min(limit, remaining)
        guard entry.uncompressedSize <= bound else { throw BookParseError.limit }
        var data = Data()
        let crc = try zip.extract(entry) { chunk in
            try Task.checkCancellation()
            guard data.count + chunk.count <= bound else { throw BookParseError.limit }
            data.append(chunk)
        }
        guard crc == entry.checksum, data.count == entry.uncompressedSize else { throw BookParseError.archive }
        remaining -= data.count
        return data
    }

    private func path(_ href: String, from book: String = "") throws -> String {
        let raw = href.prefix { $0 != "#" && $0 != "?" }
        guard let decoded = String(raw).removingPercentEncoding, !decoded.isEmpty, decoded.utf8.count <= 2048,
              !decoded.hasPrefix("/"), !decoded.contains(":"), !decoded.contains("\\"), !decoded.utf8.contains(0)
        else { throw BookParseError.archive }
        var result = book.split(separator: "/").dropLast().map(String.init)
        for part in decoded.split(separator: "/") where part != "." {
            if part == ".." {
                guard result.popLast() != nil else { throw BookParseError.archive }
            } else { result.append(String(part)) }
        }
        return result.joined(separator: "/")
    }

    // Most EPUBs have one XHTML per chapter, but not all mark the chapter name
    // as a heading. Prefer the publisher's EPUB 3 navigation or EPUB 2 NCX label.
    private func chapterTitles(_ package: EPUBXML, opf: String) throws -> [String: String] {
        var result: [String: String] = [:]
        for id in [package.navID, package.ncxID] where !id.isEmpty {
            try Task.checkCancellation()
            guard let item = package.manifest[id], let toc = try? path(item.href, from: opf),
                  let data = try? bytes(toc, limit: 2 << 20),
                  let index = try? EPUBXML(data, mode: .toc) else { continue }
            for (ref, label) in index.labels where !label.isEmpty {
                if let name = try? path(ref, from: toc), result[name] == nil {
                    result[name] = label
                }
            }
        }
        return result
    }

    // Keep full-resolution pages in the archive. Repeated chapter decorations
    // share the same thumbnail. Illustration limits do not consume the XML budget.
    private var thumbCache: [String: Data] = [:]
    private var thumbnailBytes = 8 << 20
    private var imageBudget = 32 << 20
    private func thumbnail(_ path: String) -> Data? {
        #if canImport(UIKit)
        if let hit = thumbCache[path] { return hit }
        guard thumbnailBytes > 0, imageBudget > 0, thumbCache.count < 256,
              let entry = files[path], entry.uncompressedSize <= min(imageBudget, 5 << 20) else { return nil }
        imageBudget -= Int(entry.uncompressedSize)
        let saved = remaining
        defer { remaining = saved }
        remaining = 5 << 20
        guard let raw = try? bytes(path, limit: remaining) else { return nil }
        let thumb: Data? = autoreleasepool {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                             kCGImageSourceCreateThumbnailWithTransform: true,
                                             kCGImageSourceThumbnailMaxPixelSize: 640]
            guard let source = CGImageSourceCreateWithData(raw as CFData, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return UIImage(cgImage: cg).pngData()
        }
        guard let thumb, thumb.count <= thumbnailBytes else { return nil }
        thumbnailBytes -= thumb.count
        thumbCache[path] = thumb
        return thumb
        #else
        return nil
        #endif
    }

    func read(fallback: String) throws -> EbookContent {
        let root = try EPUBXML(bytes("META-INF/container.xml", limit: 256 << 10), mode: .container)
        let opf = try path(root.rootPath)
        let package = try EPUBXML(bytes(opf, limit: 4 << 20), mode: .package)
        guard !package.spine.isEmpty else { throw BookParseError.xml }
        var sections = BookSections()
        var pictures: [EbookPicture] = []
        var publisherLayout = true
        var rich = package.rich
        // Inspect local styles once at import, within both the archive and
        // style budgets. A stylesheet we cannot classify gets original layout.
        var styleBudget = 512 << 10
        for item in package.manifest.values where !rich && item.type == "text/css" {
            try Task.checkCancellation()
            guard let name = try? path(item.href, from: opf),
                  let bytes = try? bytes(name, limit: styleBudget),
                  let css = try? EbookContent.decode(bytes) else { rich = true; break }
            remaining += bytes.count // Classification has its own budget.
            styleBudget -= bytes.count
            rich = EPUBXML.richStyle(css)
        }
        func addImage(_ path: String) throws {
            guard pictures.count < 30000 else { throw BookParseError.limit }
            guard let entry = files[path], entry.uncompressedSize <= 24 << 20,
                  ["png","jpg","jpeg","gif","webp","heic","avif","bmp","tif","tiff"].contains((path as NSString).pathExtension.lowercased()) else { return }
            pictures.append(EbookPicture(path: path, chapter: sections.count))
        }
        let titles = try chapterTitles(package, opf: opf)
        for (index, id) in package.spine.enumerated() {
            guard let item = package.manifest[id] else { throw BookParseError.xml }
            if item.type.hasPrefix("image/") {
                if index != 0 { rich = true }
                if let file = try? path(item.href, from: opf) { try addImage(file) }
                continue
            }
            guard item.type.contains("html") || item.type == "application/xml" else { continue }
            let name = try path(item.href, from: opf)
            let chapter = try EPUBXML.readChapter(bytes(name, limit: 8 << 20), name: name)
            if !chapter.hasDocumentHead { publisherLayout = false }
            // A separate cover is common even in plain novels. Keep inline
            // artwork and later illustration pages in publisher layout.
            let coverOnly = index == 0 && chapter.images.count == 1 &&
                chapter.text.trimmingCharacters(in: .whitespacesAndNewlines) == "\u{FFFC}"
            if !coverOnly && (chapter.rich || !chapter.images.isEmpty) { rich = true }
            var body = chapter.text
            var art: [Data] = []
            if !chapter.images.isEmpty {
                let pieces = body.components(separatedBy: "\u{FFFC}")
                body = pieces[0]
                let mixed = pieces.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                for (i, image) in chapter.images.enumerated() {
                    try Task.checkCancellation()
                    if let file = try? path(image, from: name) {
                        let before = pictures.count
                        try addImage(file)
                        if mixed && pictures.count > before && art.count < 24, let data = thumbnail(file) {
                            if !body.isEmpty && !body.hasSuffix("\n") { body += "\n" }
                            body += "\u{FFFC}\n"
                            art.append(data)
                        }
                    }
                    let following = pieces[i + 1]
                    body += body.hasSuffix("\n") && following.hasPrefix("\n") ? String(following.dropFirst()) : following
                }
            }
            let title = titles[name] ?? (chapter.heading.isEmpty ? chapter.title : chapter.heading)
            try sections.append(body, title: title == package.title ? "" : title, artwork: art, spinePath: name)
        }
        var cover: Data?
        if let item = package.manifest[package.coverID], item.type.hasPrefix("image/"),
           let file = try? path(item.href, from: opf) {
            cover = try? bytes(file, limit: 5 << 20)
        }
        try Task.checkCancellation()
        let imagesOnly = sections.count == 0 && !pictures.isEmpty
        if imagesOnly { try sections.append("图片书", title: fallback) }
        var content = try sections.result(title: package.title.isEmpty ? fallback : package.title,
                                          author: package.author, cover: cover)
        for index in pictures.indices { pictures[index].chapter = min(pictures[index].chapter, sections.count - 1) }
        content.pictures = pictures
        content.imagesOnly = imagesOnly
        content.supportsPublisherLayout = publisherLayout && !imagesOnly
        content.richEPUB = rich
        return content
    }
}

/// Collect only package metadata / reading order or visible text from a single spine item.
/// Never render markup in a browser or resolve URLs outside the supplied archive.
private final class EPUBXML: NSObject, XMLParserDelegate {
    enum Mode { case container, package, toc, chapter }
    struct Item {
        let href: String
        let type: String
    }

    private let mode: Mode
    private var depth = 0
    private var ignoredDepth = 0
    private var styleDepth = 0
    private var styleText = ""
    private var svgDepth = 0
    private var inBody = false
    private var collecting = ""
    private var captureDepth = 0
    private var collected = ""
    private var issue: Error?
    private(set) var rootPath = ""
    private(set) var manifest: [String: Item] = [:]
    private(set) var spine: [String] = []
    private(set) var navID = ""
    private(set) var ncxID = ""
    private(set) var labels: [(String, String)] = []
    private var currentLink = ""
    private var currentLabel = ""
    private(set) var coverID = ""
    private(set) var title = ""
    private(set) var author = ""
    private(set) var images: [String] = []
    private(set) var heading = ""
    private(set) var rich = false
    private(set) var hasDocumentHead = false
    private static let complexTags: Set<String> = [
        "table", "ruby", "math", "svg", "pre", "code", "audio", "video", "object", "figure",
        "sup", "sub", "aside", "dl", "ol", "ul"
    ]

    private static let stylePattern = try! NSRegularExpression(pattern: #"(?i)@font-face|@import|vertical-(rl|lr)|background(-image)?\s*:[^;}]*url\(|position\s*:\s*(absolute|fixed)"#)
    static func richStyle(_ css: String) -> Bool {
        stylePattern.firstMatch(in: css, range: NSRange(location: 0, length: css.utf16.count)) != nil
    }
    private(set) var text = ""
    private static let blocks: Set<String> = [
        "p", "div", "br", "li", "blockquote", "section", "aside", "article", "pre", "hr", "tr",
        "h1", "h2", "h3", "h4", "h5", "h6"
    ]

    static func readChapter(_ data: Data, name: String) throws -> EPUBXML {
        do { return try EPUBXML(data, mode: .chapter) }
        catch BookParseError.xml {
            // HTML permits the last list item to omit </li>. XHTML does not.
            // Only repair a plain-text item immediately before its list closes.
            // Parse afresh so no partially collected text or images survive.
            let source = try EbookContent.decode(data)
            guard !source.contains("<!ENTITY") else { throw BookParseError.xml }
            let repaired = source.replacingOccurrences(
                of: #"(<li\b[^<>]*>[^<>]*)(</(?:ol|ul)\s*>)"#, with: "$1</li>$2", options: .regularExpression)
            if repaired != source {
                do {
                    let chapter = try EPUBXML(Data(repaired.utf8), mode: .chapter)
                    // The embedded browser would still receive the unrepaired file.
                    chapter.hasDocumentHead = false
                    return chapter
                } catch BookParseError.xml {}
            }
            throw BookParseError.chapter((name as NSString).lastPathComponent)
        }
    }

    init(_ data: Data, mode: Mode) throws {
        self.mode = mode
        super.init()
        var source = try EbookContent.decode(data)
        guard !source.contains("<!ENTITY") else { throw BookParseError.xml }
        if mode == .chapter {
            hasDocumentHead = EbookContent.chapterHead(source) != nil
        } else if mode == .package {
            rich = source.localizedCaseInsensitiveContains("pre-paginated")
        }
        // We pass UTF-8 bytes below, even for UTF-16 documents with an encoding declaration.
        if source.hasPrefix("<?xml "), let end = source.range(of: "?>") {
            source.removeSubrange(source.startIndex..<end.upperBound)
        }
        if mode == .chapter, source.contains("&") {
            for (symbol, value) in ["nbsp": " ", "ensp": " ", "emsp": " ", "hellip": "…", "mdash": "—",
                                    "ndash": "–", "ldquo": "“", "rdquo": "”", "lsquo": "‘", "rsquo": "’",
                                    "copy": "©", "middot": "·", "shy": ""] {
                source = source.replacingOccurrences(of: "&\(symbol);", with: value)
            }
        }
        let parser = XMLParser(data: Data(source.utf8))
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        let success = parser.parse()
        try Task.checkCancellation()
        if let issue { throw issue }
        guard success, depth == 0 else { throw BookParseError.xml }
    }

    private func startCapture(_ key: String) {
        guard collecting.isEmpty else { return }
        collecting = key
        captureDepth = depth
        collected = ""
    }

    private var spacePending = false
    private var preDepth = 0

    private func appendCharacters(_ raw: String) {
        let value = raw.replacingOccurrences(of: "\u{FFFC}", with: "")
        if preDepth != 0 { text.append(value); return }
        // XML indentation and line wraps are not paragraph breaks. Keep
        // intentional word spaces across inline elements and parser callbacks.
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 9, 10, 12, 13, 32: spacePending = true
            default:
                if spacePending, !text.isEmpty, !text.hasSuffix("\n") { text.append(" ") }
                spacePending = false
                text.unicodeScalars.append(scalar)
            }
        }
    }

    private func linebreak() {
        spacePending = false
        if !text.isEmpty, text.last != "\n" { text.append("\n") }
    }

    private func check(_ parser: XMLParser) -> Bool {
        if Task.isCancelled { issue = CancellationError() }
        else if depth > 128 || manifest.count > 30000 || spine.count > 20000 || labels.count > 20000 || text.utf8.count > 12 << 20 {
            issue = BookParseError.limit
        }
        if issue != nil {
            parser.abortParsing()
            return false
        }
        return true
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attrs: [String: String] = [:]) {
        depth += 1
        guard check(parser), ignoredDepth == 0 else { return }
        let tag = elementName.split(separator: ":").last?.lowercased() ?? ""
        switch mode {
        case .container:
            if tag == "rootfile", rootPath.isEmpty { rootPath = attrs["full-path"] ?? "" }
        case .package:
            if tag == "title", title.isEmpty { startCapture(tag) }
            if tag == "creator", author.isEmpty { startCapture(tag) }
            if tag == "item", let id = attrs["id"], !id.isEmpty, let href = attrs["href"] {
                manifest[id] = Item(href: href, type: (attrs["media-type"] ?? "application/xhtml+xml").lowercased())
                let properties = attrs["properties"]?.split(whereSeparator: \.isWhitespace) ?? []
                if properties.contains("cover-image") { coverID = id }
                if properties.contains("nav") { navID = id }
                if attrs["media-type"] == "application/x-dtbncx+xml" { ncxID = id }
            }
            if tag == "meta", attrs["name"] == "cover", coverID.isEmpty {
                coverID = attrs["content"] ?? ""
            }
            if tag == "itemref", let ref = attrs["idref"] { spine.append(ref) }
        case .toc:
            if tag == "a", let ref = attrs["href"] {
                currentLink = ref
                startCapture("link")
            } else if tag == "text" {
                startCapture("ncx")
            } else if tag == "content", let ref = attrs["src"] {
                labels.append((ref, currentLabel))
                currentLabel = ""
            }
        case .chapter:
            // A stylesheet link is common in every chapter. Inspect actual
            // CSS, not the entire XHTML text of every resource.
            if !rich, let style = attrs["style"] ?? attrs["STYLE"] { rich = Self.richStyle(style) }
            if !rich && tag == "style" { styleDepth = depth }
            if inBody && (Self.complexTags.contains(tag) || (tag == "a" && attrs["href"]?.contains("#") == true)) {
                rich = true
            }
            if tag == "svg" && svgDepth == 0 { svgDepth = depth }
            if inBody && (tag == "img" || tag == "image"), attrs["hidden"] == nil, attrs["aria-hidden"] != "true",
               let ref = attrs["src"] ?? attrs["xlink:href"] ?? attrs["href"], ref.utf8.count <= 2048 {
                guard images.count < 30000 else { issue = BookParseError.limit; parser.abortParsing(); return }
                images.append(ref)
                text.append("\u{FFFC}")
            }
            if ["style", "script", "noscript", "rt", "rp"].contains(tag)
                || attrs["hidden"] != nil || attrs["aria-hidden"] == "true" {
                ignoredDepth = depth
                return
            }
            if tag == "body" { inBody = true }
            if tag == "pre" { preDepth = depth }
            if !inBody && tag == "title" && title.isEmpty { startCapture("title") }
            if inBody && Self.blocks.contains(tag) { linebreak() }
            if inBody && heading.isEmpty && ["h1", "h2", "h3", "h4", "h5", "h6"].contains(tag) {
                startCapture("heading")
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if styleDepth != 0 {
            if styleText.utf8.count + string.utf8.count <= 512 << 10 { styleText += string }
            else { rich = true }
            return
        }
        guard svgDepth == 0 else { return }
        guard check(parser), ignoredDepth == 0 else { return }
        if inBody { appendCharacters(string) }
        if !collecting.isEmpty && collected.utf8.count < 2048 { collected.append(contentsOf: string.prefix(512)) }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        defer { if depth == svgDepth { svgDepth = 0 }; depth -= 1 }
        if ignoredDepth > 0 {
            if depth == styleDepth {
                rich = rich || Self.richStyle(styleText)
                styleText = ""
                styleDepth = 0
            }
            if depth == ignoredDepth { ignoredDepth = 0 }
            return
        }
        let tag = elementName.split(separator: ":").last?.lowercased() ?? ""
        if depth == captureDepth {
            let value = String(collected.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(200))
            switch collecting {
            case "title": title = value
            case "creator": author = value
            case "heading": heading = value
            case "link": labels.append((currentLink, value))
            case "ncx": currentLabel = value
            default: break
            }
            collecting = ""
            captureDepth = 0
        }
        if inBody && Self.blocks.contains(tag) { linebreak() }
        if depth == preDepth { preDepth = 0 }
        if tag == "body" { inBody = false }
    }
}

/// Keep a single on-demand archive index. No extracted images are written to disk.
actor EbookPictureSource {
    private let url: URL
    private var archive: EPUBBook?
    private var kindle: MobipocketBook?
    init(url: URL) { self.url = url }
    func data(_ path: String) throws -> Data {
        try Task.checkCancellation()
        if ["azw", "mobi"].contains(url.pathExtension.lowercased()) {
            if kindle == nil { kindle = try MobipocketBook(url: url) }
            guard let kindle else { throw BookParseError.mobi }
            return try kindle.picture(path)
        }
        if archive == nil { archive = try EPUBBook(url) }
        guard let archive else { throw BookParseError.archive }
        return try archive.imageData(path)
    }
}

/// Unencrypted Mobipocket / PalmDOC records only. Treat the markup as inert
/// text and read image bytes from the book itself, never from embedded URLs.
private struct MobipocketBook {
    private let data: Data
    private let offsets: [Int]

    init(url: URL) throws {
        let raw = try Data(contentsOf: url, options: .mappedIfSafe)
        guard raw.count >= 86, raw.count <= 256 << 20, raw[60..<68].elementsEqual("BOOKMOBI".utf8)
        else { throw BookParseError.mobi }
        let count = Int(raw[76]) * 256 + Int(raw[77])
        guard count >= 1, 78 + 8 * count <= raw.count else { throw BookParseError.mobi }
        var list: [Int] = []
        for i in 0..<count {
            let p = 78 + 8 * i
            let offset = raw[p..<(p + 4)].reduce(0) { $0 * 256 + Int($1) }
            guard offset >= (list.last ?? (78 + count * 8)), offset <= raw.count else { throw BookParseError.mobi }
            list.append(offset)
        }
        list.append(raw.count)
        data = raw
        offsets = list
    }

    private func record(_ i: Int) throws -> Data {
        guard i >= 0, i < offsets.count - 1 else { throw BookParseError.mobi }
        let range = offsets[i]..<offsets[i+1]
        guard range.count <= 24 << 20 else { throw BookParseError.limit }
        return data.subdata(in: range)
    }

    func picture(_ key: String) throws -> Data {
        guard let index = Int(key), index > 0 else { throw BookParseError.mobi }
        return try record(index)
    }

    func read(fallback: String) throws -> EbookContent {
        let header = try record(0)
        guard header.count >= 112, header[16..<20].elementsEqual("MOBI".utf8) else { throw BookParseError.mobi }
        func field(_ offset: Int, _ size: Int = 4) -> Int {
            header[offset..<(offset + size)].reduce(0) { $0 * 256 + Int($1) }
        }
        guard field(12, 2) == 0 else { throw BookParseError.locked }
        let compression = field(0, 2), textSize = field(4), records = field(8, 2)
        guard [1, 2].contains(compression), field(36) <= 7, records < offsets.count - 1,
              field(20) >= 96, field(20) + 16 <= header.count else { throw BookParseError.mobi }
        guard textSize <= 32 << 20 else { throw BookParseError.limit }
        let flags = field(20) >= 228 ? field(242, 2) : 0
        var bytes = Data()
        for i in 0..<records {
            try Task.checkCancellation()
            let block = try record(i + 1)
            guard block.count <= 1 << 20 else { throw BookParseError.limit }
            var end = block.count
            for _ in 0..<(flags >> 1).nonzeroBitCount {
                var length = 0, shift = 0, done = false
                for j in 0..<min(end, 4) {
                    let byte = Int(block[end - 1 - j])
                    length |= (byte & 127) << shift
                    shift += 7
                    if byte & 128 != 0 { done = true; break }
                }
                guard done, length > 0, length <= end else { throw BookParseError.mobi }
                end -= length
            }
            if flags & 1 != 0 {
                guard end > 0 else { throw BookParseError.mobi }
                end -= Int(block[end - 1] & 3) + 1
            }
            guard end >= 0 else { throw BookParseError.mobi }
            if compression == 1 { bytes.append(block.prefix(end)) }
            else { try Self.decode(block, end: end, into: &bytes) }
            guard bytes.count <= textSize + 65536 else { throw BookParseError.limit }
        }
        guard bytes.count >= textSize else { throw BookParseError.mobi }
        let encoding: String.Encoding
        switch field(28) {
        case 65001: encoding = .utf8
        case 1252: encoding = .windowsCP1252
        default: throw BookParseError.encoding
        }
        let first = field(108)
        let titleStart = field(84), titleLength = field(88)
        var name = fallback
        if titleLength > 0, titleLength < 2048, titleStart + titleLength <= header.count,
           let title = String(data: header[titleStart..<(titleStart + titleLength)], encoding: encoding), !title.isEmpty {
            name = title
        }
        guard let markup = String(data: bytes.prefix(textSize), encoding: encoding) else { throw BookParseError.encoding }
        var refs: [Int] = []
        var plain = "", tag = "", hidden = "", inside = false
        for ch in markup {
            if ch == "<" { inside = true; tag = ""; continue }
            if inside {
                if ch != ">" { if tag.utf8.count < 2048 { tag.append(ch) }; continue }
                inside = false
                let key = tag.prefix { !$0.isWhitespace }.lowercased()
                if !hidden.isEmpty {
                    if key == "/" + hidden { hidden = "" }
                    continue
                }
                if ["script", "style", "head"].contains(key) { hidden = key; continue }
                if ["p","/p","br","br/","div","/div","h1","h2","/h1","/h2","mbp:pagebreak"].contains(key) {
                    if plain.last != "\n" { plain.append("\n") }
                } else if key == "img", let pos = tag.range(of: "recindex=", options: .caseInsensitive),
                          let i = Int(tag[pos.upperBound...].drop(while: { $0 == "'" || $0 == "\"" }).prefix(10).prefix(while: { $0.isNumber })),
                          i > 0, refs.count < 30000 { refs.append(first + i - 1) }
            } else if hidden.isEmpty && ch != "\0" { plain.append(ch) }
        }
        for (code, ch) in [("&nbsp;", " "), ("&gt;", ">"), ("&lt;", "<"), ("&quot;", "\""), ("&amp;", "&")] {
            plain = plain.replacingOccurrences(of: code, with: ch)
        }
        var sections = BookSections()
        try sections.appendText(plain)
        var pictures: [EbookPicture] = []
        if first > records && first < offsets.count - 1 {
            if refs.isEmpty { refs = Array(first..<min(first + 30000, offsets.count - 1)) }
            for i in refs where i >= first && i < offsets.count - 1 {
                try Task.checkCancellation()
                let start = offsets[i], end = offsets[i + 1]
                guard end - start >= 8, end - start <= 24 << 20 else { continue }
                let prefix = data[start..<(start+8)]
                if prefix.starts(with: [0xff,0xd8,0xff]) || prefix.starts(with: [0x89,0x50,0x4e,0x47]) ||
                    prefix.starts(with: "GIF8".utf8) {
                    pictures.append(EbookPicture(path: String(i), chapter: 0))
                }
            }
        }
        let only = sections.count == 0 && !pictures.isEmpty
        if only { try sections.append("图片书", title: name) }
        var result = try sections.result(title: name)
        result.imagesOnly = only
        result.pictures = pictures
        if let pic = pictures.first, let i = Int(pic.path), offsets[i+1] - offsets[i] <= 5 << 20 {
            result.cover = try? record(i)
        }
        return result
    }

    private static func decode(_ block: Data, end: Int, into result: inout Data) throws {
        let base = result.count
        var i = 0
        while i < end {
            guard result.count - base < 65536 else { throw BookParseError.limit }
            let code = Int(block[i])
            i += 1
            switch code {
            case 1...8:
                guard i + code <= end else { throw BookParseError.mobi }
                result.append(block[i..<(i + code)])
                i += code
            case 128...191:
                guard i < end else { throw BookParseError.mobi }
                let pair = (code & 63) * 256 + Int(block[i])
                i += 1
                let distance = pair >> 3
                guard distance > 0, distance <= result.count - base else { throw BookParseError.mobi }
                for _ in 0..<((pair & 7) + 3) { result.append(result[result.count - distance]) }
            case 192...255:
                result.append(32)
                result.append(UInt8(code ^ 128))
            default: result.append(UInt8(code))
            }
        }
    }
}
