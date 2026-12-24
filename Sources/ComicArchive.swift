import Foundation
import ZIPFoundation

struct ComicArchive {
    private let archive: Archive
    private var indexed: [String: Entry] = [:]
    private let byteLimit = 48 * 1024 * 1024

    init(url: URL) throws {
        archive = try Archive(url: url, accessMode: .read)
        for entry in archive where entry.type == .file && Self.isVisibleImage(entry.path) {
            try Task.checkCancellation()
            if indexed[entry.path] == nil { indexed[entry.path] = entry }
        }
    }

    var pages: [ComicPage] { ComicPage.sorted(Array(indexed.keys)) }

    var cover: ComicPage? {
        guard let name = indexed.keys.sorted().first(where: {
            ComicKind.isCover(($0 as NSString).lastPathComponent)
        }) else { return nil }
        return ComicPage(id: name, label: name)
    }

    func read(_ page: ComicPage) throws -> Data {
        guard let entry = indexed[page.id], entry.uncompressedSize <= byteLimit else {
            throw ComicError.invalidArchive
        }
        if entry.uncompressedSize >= 256 * 1024,
           let mapped = archive.mappedStoredBytes(entry, limit: byteLimit) {
            try Task.checkCancellation()
            guard mapped.crc32(checksum: 0) == entry.checksum else { throw ComicError.invalidArchive }
            try Task.checkCancellation()
            return mapped
        }
        var data = Data()
        data.reserveCapacity(Int(entry.uncompressedSize))
        let crc = try archive.extract(entry) { chunk in
            try Task.checkCancellation()
            guard data.count + chunk.count <= byteLimit else { throw ComicError.invalidArchive }
            data.append(chunk)
        }
        guard crc == entry.checksum else { throw ComicError.invalidArchive }
        return data
    }

    private static func isVisibleImage(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        return !path.hasPrefix("/") && !path.contains("\\")
            && components.allSatisfy { !$0.hasPrefix(".") && $0 != "__MACOSX" }
            && ComicKind.isImage(path)
    }
}

// A binding is an explicit library UUID, never a chapter title, path or page number.
// Never fall back to the legacy global index: its entries have no proven owner.
actor ComicDanmaku {
    static let shared = ComicDanmaku(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ComicDanmaku"))
    private let root: URL
    private var active: (owner: UUID, files: DanmakuFiles)?

    init(root: URL) { self.root = root.appendingPathComponent("works", isDirectory: true) }

    private func files(for owner: UUID) -> DanmakuFiles {
        if let active, active.owner == owner { return active.files }
        let files = DanmakuFiles(root: root.appendingPathComponent(owner.uuidString, isDirectory: true))
        active = (owner, files)
        return files
    }

    func binding(in candidates: [UUID]) -> UUID? {
        candidates.first { owner in
            let index = root.appendingPathComponent(owner.uuidString).appendingPathComponent("index.json")
            return FileManager.default.fileExists(atPath: index.path)
        }
    }

    func comments(for owner: UUID, chapter: String, page: String) throws -> [String] {
        try files(for: owner).comments(chapter: chapter, page: page)
    }

    func install(_ package: DanmakuPackage, for owner: UUID) throws {
        try files(for: owner).install(package)
    }

    nonisolated static func mutedKey(_ owner: UUID) -> String { "comic.danmaku.muted." + owner.uuidString }
}

// Both the alias index and the decoded-page cache belong to just one work.
private final class DanmakuFiles {
    typealias Pages = DanmakuPackage.Pages
    private let root: URL
    private var names: [String: UUID]?
    private var recent: (id: UUID, pages: Pages)?
    private var index: URL { root.appendingPathComponent("index.json") }

    init(root: URL) { self.root = root }

    private func lookup() throws -> [String: UUID] {
        if let names { return names }
        if !FileManager.default.fileExists(atPath: index.path) { return [:] }
        let result = try JSONDecoder().decode([String: UUID].self, from: Data(contentsOf: index))
        names = result
        return result
    }

    func comments(chapter: String, page: String) throws -> [String] {
        let path = page as NSString
        let stem = (path.lastPathComponent as NSString).deletingPathExtension
        guard let number = Int(stem), number > 0 else { return [] }
        let folder = (path.deletingLastPathComponent as NSString).lastPathComponent
        let aliases = try lookup()
        guard let id = aliases[folder] ?? aliases[chapter] else { return [] }
        return try read(id)[String(number)] ?? []
    }

    private func file(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".json") }

    private func read(_ id: UUID) throws -> Pages {
        if let recent, recent.id == id { return recent.pages }
        let pages = try JSONDecoder().decode(Pages.self, from: Data(contentsOf: file(id)))
        recent = (id, pages)
        return pages
    }

    // Write changed chapters under fresh keys, then atomically switch the index.
    // A single page import replaces only that page. A cancelled import exposes nothing.
    func install(_ package: DanmakuPackage) throws {
        let original = try lookup()
        var updated = original
        let groups = Dictionary(grouping: package.aliases.keys, by: { package.aliases[$0]! })
        let previous = Dictionary(grouping: original.keys, by: { original[$0]! })
        let encoder = JSONEncoder()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var staged = Set<UUID>()
        var replaced = Set<UUID>()
        do {
            for (key, incoming) in package.chapters {
                try Task.checkCancellation()
                guard let titles = groups[key] else { throw ComicError.invalidArchive }
                let matches = Set(titles.compactMap { original[$0] })
                guard matches.count <= 1 else { throw ComicError.invalidArchive }
                var pages = incoming
                let id = UUID()
                if let old = matches.first {
                    guard replaced.insert(old).inserted else { throw ComicError.invalidArchive }
                    pages = try read(old).merging(incoming) { _, new in new }
                    for title in previous[old] ?? [] { updated[title] = id }
                }
                for title in titles { updated[title] = id }
                try encoder.encode(pages).write(to: file(id), options: .atomic)
                staged.insert(id)
            }
            try Task.checkCancellation()
            try encoder.encode(updated).write(to: index, options: .atomic)
        } catch {
            for id in staged { try? FileManager.default.removeItem(at: file(id)) }
            throw error
        }
        names = updated
        recent = nil
        for id in replaced { try? FileManager.default.removeItem(at: file(id)) }
    }
}

struct DanmakuPackage: Sendable {
    typealias Pages = [String: [String]]
    let comic: String?
    let aliases: [String: String]
    let chapters: [String: Pages]
    let pageCount: Int
    let lineCount: Int
    private static let limit = 48 << 20

    private struct Document: Decodable {
        let format: String
        let version: Int
        let comic: String
        let chapters: [String: Pages]
    }

    private struct Original: Decodable {
        struct Row: Decodable { let text: String }
        let format: String?
        let version: Int?
        let chapter: Int?
        let title: String?
        let page: Int
        let pageCount: Int?
        let rows: [Row]
    }

    private init(comic: String?, aliases: [String: String], chapters: [String: Pages]) throws {
        func validTitle(_ text: String) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count < 512
        }
        guard comic.map(validTitle) ?? true, !chapters.isEmpty, chapters.count <= 2000,
              aliases.count <= 5000, aliases.keys.allSatisfy(validTitle),
              Set(aliases.values) == Set(chapters.keys) else { throw ComicError.invalidArchive }
        var pages = 0, lines = 0
        var containsText = false
        for chapter in chapters.values {
            try Task.checkCancellation()
            guard !chapter.isEmpty else { throw ComicError.invalidArchive }
            for (key, comments) in chapter {
                guard let page = Int(key), (1...99999).contains(page), String(page) == key,
                      comments.count <= 5000, comments.allSatisfy({ $0.utf8.count <= 4096 }) else {
                    throw ComicError.invalidArchive
                }
                if !containsText {
                    containsText = comments.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                }
                pages += 1
                lines += comments.count
                guard pages <= 100000, lines <= 1000000 else { throw ComicError.invalidArchive }
            }
        }
        guard containsText else { throw ComicError.remote("没有可导入的弹幕。") }
        self.comic = comic
        self.aliases = aliases
        self.chapters = chapters
        pageCount = pages
        lineCount = lines
    }

    static func load(_ url: URL) async throws -> Self {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ComicError.missingFile }
        let decoder = JSONDecoder()
        switch url.pathExtension.lowercased() {
        case "json":
            guard let size = info.fileSize, size > 0, size <= limit else {
                throw ComicError.remote("弹幕 JSON 不能为空或超过 48 MB。")
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            try Task.checkCancellation()
            if let doc = try? decoder.decode(Document.self, from: data) {
                guard doc.format == "manga-danmaku", doc.version == 1 else { throw ComicError.invalidArchive }
                var aliases = [String: String]()
                for title in doc.chapters.keys {
                    let name = chapterDisplayName(title)
                    guard aliases.updateValue(title, forKey: name) == nil else { throw ComicError.invalidArchive }
                }
                return try Self(comic: doc.comic, aliases: aliases, chapters: doc.chapters)
            }
            // A native per-page export has both a source sequence and a title.
            // The sequence (e.g. 419) need not be the printed chapter number (404).
            let row = try decoder.decode(Original.self, from: data)
            guard row.format == nil, row.version == nil, let seq = row.chapter, (1...9999).contains(seq), let title = row.title,
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  row.page <= (row.pageCount ?? 99999) else { throw ComicError.invalidArchive }
            let folder = String(format: "%04d ", seq) + title
            let aliases = [folder: String(seq), restoredTitle(folder): String(seq)]
            return try Self(comic: nil, aliases: aliases, chapters: [String(seq): [String(row.page): row.rows.map(\.text)]])
        case "zip": return try readZip(url)
        default: throw ComicError.invalidArchive
        }
    }

    private static func restoredTitle(_ folder: String) -> String {
        let title = folder.dropFirst(5)
        let digits = title.prefix(while: { $0.isNumber })
        if let n = Int(digits), (1...9999).contains(n) {
            let subtitle = title.dropFirst(digits.count).drop(while: { ".、 ".contains($0) })
            return String(format: "第%03d话 ", n) + subtitle
        }
        if title.hasPrefix("【番外】") { return "番外 " + title.dropFirst(4) }
        return "特别篇 " + title
    }

    private static func readZip(_ url: URL) throws -> Self {
        let zip = try Archive(url: url, accessMode: .read)
        let decoder = JSONDecoder()
        var budget = limit
        var indexed = false
        func data(_ entry: Entry) throws -> Data {
            var bytes = Data()
            let bound = min(budget, 1 << 20)
            guard entry.uncompressedSize <= bound else { throw ComicError.invalidArchive }
            let crc = try zip.extract(entry) { chunk in
                try Task.checkCancellation()
                guard bytes.count + chunk.count <= bound else { throw ComicError.invalidArchive }
                bytes.append(chunk)
            }
            guard crc == entry.checksum, bytes.count == entry.uncompressedSize else { throw ComicError.invalidArchive }
            budget -= bytes.count
            return bytes
        }
        var aliases: [String: String] = [:]
        var chapters: [String: Pages] = [:]
        for (offset, entry) in zip.enumerated() {
            try Task.checkCancellation()
            guard offset < 12000 else { throw ComicError.invalidArchive }
            guard entry.type == .file, entry.path.hasSuffix(".json") else { continue }
            let path = entry.path.split(separator: "/").map(String.init)
            if entry.path == "index.json" {
                guard !indexed, aliases.isEmpty else { throw ComicError.invalidArchive }
                indexed = true
                aliases = try decoder.decode([String: String].self, from: data(entry))
            } else if path.count == 2, path[0] == "chapters", let id = Int((path[1] as NSString).deletingPathExtension) {
                guard (1...99999).contains(id), chapters[String(id)] == nil else { throw ComicError.invalidArchive }
                chapters[String(id)] = try decoder.decode(Pages.self, from: data(entry))
            } else if path.count == 3, path[1] == "弹幕", let id = Int(path[0].prefix(4)),
                      let page = Int((path[2] as NSString).deletingPathExtension) {
                let original = try decoder.decode(Original.self, from: data(entry))
                guard !indexed, (1...9999).contains(id), original.page == page,
                      chapters[String(id)]?[String(page)] == nil else { throw ComicError.invalidArchive }
                let key = String(id)
                aliases[path[0]] = key
                aliases[restoredTitle(path[0])] = key
                chapters[key, default: [:]][String(page)] = original.rows.map(\.text)
            }
        }
        let name = url.lastPathComponent
        let comic = name.lowercased().hasSuffix(".弹幕.zip") ? String(name.dropLast(".弹幕.zip".count)) : nil
        return try Self(comic: comic, aliases: aliases, chapters: chapters)
    }
}
