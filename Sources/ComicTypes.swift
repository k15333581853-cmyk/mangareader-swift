import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

enum ComicKind: String, Codable {
    case folder, archive, images, pdf

    var symbol: String {
        switch self {
        case .folder: "folder.fill"
        case .archive: "book.closed"
        case .images: "photo.on.rectangle"
        case .pdf: "doc.richtext"
        }
    }

    static func file(_ name: String) -> Self? {
        switch (name as NSString).pathExtension.lowercased() {
        case "cbz", "zip": .archive
        case "pdf": .pdf
        default: nil
        }
    }

    static func isImage(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["jpeg", "jpg", "png", "webp", "heic"].contains(ext)
    }

    static func isCover(_ name: String) -> Bool {
        let stem = (name as NSString).deletingPathExtension.lowercased()
        return ["cover", "folder", "封面"].contains(stem)
    }
}

// Keep the opening chapter at slot zero. Earlier chapters grow towards
// negative slots, so inserting pages never changes an existing page ID.
struct StripWindow<Element>: RandomAccessCollection {
    private var before: [Element] = []
    private var after: [Element] = []

    var startIndex: Int { -before.count }
    var endIndex: Int { after.count }
    subscript(index: Int) -> Element { index < 0 ? before[-1 - index] : after[index] }

    mutating func prepend(_ value: Element) { before.append(value) }
    mutating func append(_ value: Element) { after.append(value) }
}

struct StripRow: Identifiable, Hashable {
    let slot: Int
    let page: Int
    var id: String { "\(slot):\(page)" }

    init(_ slot: Int, _ page: Int) {
        self.slot = slot
        self.page = page
    }

    init?(_ id: String) {
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let slot = Int(parts[0]), let page = Int(parts[1]),
              page >= 0 else { return nil }
        self.init(slot, page)
    }

    static func shouldLoadNeighbor(active: Int, slots: Range<Int>, distance: Int,
                                   backwards: Bool, lowMemory: Bool) -> Bool {
        guard !slots.isEmpty, distance >= 0, distance < (lowMemory ? 2 : 7) else { return false }
        return active == (backwards ? slots.lowerBound : slots.upperBound - 1)
    }
}

enum StripContinuation {
    static func pulledPastStart(dx: CGFloat, dy: CGFloat, offset: CGFloat, start: CGFloat, restoring: Bool) -> Bool {
        !restoring && dy >= 20 && dy > abs(dx) && offset <= start + 1
    }

    // Only an intentional forward drag released at the true lower bound.
    // Restoring, rotating, tapping and decelerating do not supply a drag.
    static func pulledPastEnd(dx: CGFloat, dy: CGFloat, offset: CGFloat, end: CGFloat,
                              loaded: Bool, restoring: Bool) -> Bool {
        loaded && !restoring && dy <= -20 && -dy > abs(dx) && offset >= end - 1
    }
}

enum ReadingStyle: String, CaseIterable, Codable {
    case leftToRight, rightToLeft, vertical, spreads

    var label: String {
        switch self {
        case .leftToRight: "从左向右"
        case .rightToLeft: "从右向左"
        case .vertical: "纵向滚动"
        case .spreads: "横屏对页"
        }
    }

    // Both readers use the entire paper width, including a two-page spread.
    // Keep the middle for controls, and reverse only the logical direction.
    func tapStep(at fraction: CGFloat) -> Int {
        guard fraction.isFinite, !(0.38...0.62).contains(fraction) else { return 0 }
        return (fraction > 0.5) != (self == .rightToLeft) ? 1 : -1
    }

    // A strip ignores side taps entirely. Zero still means "toggle tools".
    func tapStep(at fraction: CGFloat, comicMode: Bool) -> Int? {
        let step = tapStep(at: fraction)
        return comicMode && self == .vertical && step != 0 ? nil : step
    }

    func swipeStep(dx: CGFloat, dy: CGFloat, velocity: CGFloat, width: CGFloat) -> Int? {
        guard self != .vertical, width > 0, abs(dx) > abs(dy),
              abs(dx) >= min(60, width * 0.12) || (abs(dx) > 10 && abs(velocity) > 500 && dx * velocity > 0)
        else { return nil }
        return (dx < 0) != (self == .rightToLeft) ? 1 : -1
    }

    func visiblePages(at index: Int, count: Int, wide: Bool) -> [Int] {
        guard count > 0 else { return [] }
        let page = max(0, min(index, count - 1))
        guard self == .spreads, wide, page > 0 else { return [page] }
        let first = 1 + ((page - 1) / 2) * 2
        return first + 1 < count ? [first, first + 1] : [first]
    }

    func leaf(at index: Int, count: Int, wide: Bool) -> Int {
        visiblePages(at: index, count: count, wide: wide).first ?? 0
    }

    func turn(from index: Int, count: Int, wide: Bool, forward: Bool) -> Int? {
        guard count > 0 else { return nil }
        let visible = visiblePages(at: index, count: count, wide: wide)
        let target = forward ? (visible.last ?? index) + 1 : (visible.first ?? index) - 1
        guard target >= 0, target < count else { return nil }
        return leaf(at: target, count: count, wide: wide)
    }

}

enum EnhancementScale: Int, CaseIterable {
    case two = 2, four = 4
    var inputPixelLimit: Int { self == .four ? 2_000_000 : 4_000_000 }
    var inputEdgeLimit: Int { self == .four ? 4000 : 5000 }
    var limitDescription: String {
        self == .four ? "4× 支持单页不超过 200 万像素、最长边 4000 像素，处理时间更长。" : "2× 支持单页不超过 400 万像素、最长边 5000 像素。"
    }
}

enum ComicError: LocalizedError {
    case invalidName, duplicateName, missingFile, emptyChapter, invalidImage, largeImage, invalidArchive
    case unreadablePDF, lockedPDF
    case invalidMove, directoryTooDeep, importBusy, emptyImport, ownLibrary, remote(String), modelUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidName: "请输入有效的文件名。"
        case .duplicateName: "目标目录已有同名项目。"
        case .missingFile: "找不到文件。请检查来源或重新导入。"
        case .emptyChapter: "这个章节里没有可显示的页面。"
        case .invalidImage: "无法读取这一页。"
        case .largeImage: "此页超过增强处理上限，仍可查看原图。"
        case .invalidArchive: "压缩包已损坏、已加密或含有过大的页面。"
        case .unreadablePDF: "暂时无法解析这个 PDF，可能是文件结构兼容问题或数据不完整。可尝试下载离线阅读。"
        case .lockedPDF: "这个 PDF 需要打开密码，暂不能直接阅读。"
        case .invalidMove: "请选择其他目标目录。"
        case .directoryTooDeep: "文件夹层级过深。"
        case .importBusy: "当前导入完成后即可继续操作。"
        case .emptyImport: "这个文件夹里没有可导入的 PDF、CBZ、ZIP 或漫画图片。"
        case .ownLibrary: "你选中了漫画书库自己的目录。可以在 App 的「目录」里直接打开。"
        case .remote(let message): message
        case .modelUnavailable: "无法载入 2× 增强模型。"
        }
    }
}

func naturalKey(_ name: String) -> String {
    let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                              locale: Locale(identifier: "en_US_POSIX"))
    var key = ""
    var digits = ""

    func flushDigits() {
        guard !digits.isEmpty else { return }
        let significant = String(digits.drop(while: { $0 == "0" }))
        let value = significant.isEmpty ? "0" : significant
        key += String(format: "%06d", value.count) + ":" + value + ":" + String(format: "%06d", digits.count)
        digits = ""
    }

    for character in folded {
        if let number = character.wholeNumberValue, (0...9).contains(number) {
            digits += String(number)
        } else {
            flushDigits()
            key.append(character)
        }
    }
    flushDigits()
    return key
}

func validFileName(_ name: String) -> Bool {
    !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\")
        && name.utf8.count <= 240 && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

func chapterDisplayName(_ file: String) -> String {
    ComicKind.file(file) == nil ? file : (file as NSString).deletingPathExtension
}

// Presentation only. File names, page keys and the natural order in the
// library remain untouched, even when a source uses a separate import index.
struct ShelfChapterName {
    enum Group { case span, volume, extra }
    var number: Int?
    var lastNumber: Int?
    var group: Group?
    var title: String
    private var format = ""
    var isVolume: Bool { group == .span || group == .volume }
    var shortCaption: String {
        guard let number else { return title }
        if let lastNumber { return "第 \(number)–\(lastNumber) 话" }
        return group == .volume ? "第 \(number) 卷" : "第 \(number) 话"
    }
    var caption: String {
        guard number != nil, !title.isEmpty else { return shortCaption }
        return shortCaption + " · " + title
    }
    func follows(_ previous: Self) -> Bool {
        guard isVolume, group == previous.group, format == previous.format,
              let number, let previousEnd = previous.lastNumber ?? previous.number else { return false }
        return number > previousEnd
    }

    private static let span = try? NSRegularExpression(
        pattern: #"^(?:第\s*)?([0-9]{1,6})\s*[-–—~～至]\s*([0-9]{1,6})\s*(?:[话話回集章])?$"#)
    private static let volume = try? NSRegularExpression(
        pattern: #"(?i)^(?:(?:第\s*)?([0-9]{1,5})\s*[卷巻]|vol(?:ume)?\.?\s*([0-9]{1,5}))[\s.．、:：_·\-]*(.*)$"#)
    private static let chapter = try? NSRegularExpression(
        pattern: #"(?i)^(?:第\s*|ch(?:apter)?\.?\s*)?([0-9]{1,6})(?:\s*[话話回集章]|(?=[\s.．、:：_·\-]|$))[\s.．、:：_·\-]*(.*)$"#)
    private static let sequence = try? NSRegularExpression(
        pattern: #"^0[0-9]{3}\s+((?:第\s*)?[0-9]{1,4}[话話回集章.．、\s].+)$"#)

    init(_ file: String) {
        let raw = chapterDisplayName(file).trimmingCharacters(in: .whitespacesAndNewlines)
        title = raw
        var text = raw
        if let prefix = text.split(separator: " ", maxSplits: 1).first,
           ["CBZ", "ZIP", "PDF"].contains(prefix.uppercased()), text.count > prefix.count {
            format = prefix.uppercased()
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        func fields(_ pattern: NSRegularExpression?, _ input: String) -> [String]? {
            guard let match = pattern?.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) else { return nil }
            return (1..<match.numberOfRanges).map { index in
                guard let range = Range(match.range(at: index), in: input) else { return "" }
                return String(input[range])
            }
        }
        if let match = fields(Self.span, text), let low = Int(match[0]), let high = Int(match[1]), low < high {
            group = .span
            number = low
            lastNumber = high
            title = ""
        } else if let match = fields(Self.volume, text) {
            group = .volume
            number = Int(match[0]) ?? Int(match[1])
            title = match[2]
        } else if ["番外", "特别篇", "特別篇", "外传", "外傳"].contains(where: { text.hasPrefix($0) }) {
            group = .extra
            title = text
        } else if let match = fields(Self.chapter, fields(Self.sequence, text)?.first ?? text) {
            number = Int(match[0])
            title = match[1]
        }
    }
}

func shelfChapterCaption(_ name: String) -> String { ShelfChapterName(name).caption }

struct ChapterReference: Identifiable, Hashable, Sendable {
    var isRemote: Bool { !url.isFileURL }
    let id: String
    let name: String
    let url: URL
    let kind: ComicKind
    let version: String
    let parentID: String
    let remoteKey: String
}

extension ComicKind: Sendable {}

struct ReadingRecord: Codable, Sendable {
    var key = ""
    var page = 0
    var fraction = 0.0
    var style = ReadingStyle.vertical
    var epubProgression: Double? = nil
}

/// A persisted EPUB position is the leading edge of the page. Readium snaps
/// down to the nearest column, so point inside that page while WebKit loads.
/// Keep the exact leading edge for bookmarks, reflow and scroll mode.
struct EPUBPageAnchor {
    let start: Double

    func landing(end: Double, scroll: Bool) -> Double {
        guard !scroll, start > 0, end.isFinite, end > start, end <= 1 else { return start }
        return start + (end - start) * 0.4
    }

    func isVisible(in range: ClosedRange<Double>) -> Bool {
        let epsilon = (range.upperBound - range.lowerBound) * 0.000001
        return start >= range.lowerBound - epsilon &&
            (start < range.upperBound - epsilon || range.upperBound == 1)
    }

    func retry(pageCount: Int, scroll: Bool) -> Double {
        guard !scroll, start > 0, pageCount > 0 else { return start }
        let pages = Double(pageCount)
        return (min(pages - 1, floor(start * pages + 0.000001)) + 0.5) / pages
    }
}

extension ReadingStyle: Sendable {}

struct ReaderBookmark: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let pageKey: String
    let pageNumber: Int
    let date: Date
    var note: String? = nil
    var noteCreatedAt: Date? = nil
    var epubProgression: Double? = nil
}

struct ComicPage: Identifiable, Hashable, Sendable {
    let id: String
    let label: String

    static func sorted(_ paths: [String]) -> [ComicPage] {
        let normalized = paths.map {
            (path: $0, order: $0.split(separator: "/").map { naturalKey(String($0)) }.joined(separator: "/"))
        }
        let sorted = normalized.sorted { ($0.order, $0.path) < ($1.order, $1.path) }
        let readable = sorted.filter { !ComicKind.isCover(($0.path as NSString).lastPathComponent) }
        return (readable.isEmpty ? sorted : readable).map {
            ComicPage(id: $0.path, label: ($0.path as NSString).lastPathComponent)
        }
    }
}

// A recycled row can synchronously reuse a decoded page during its first layout.
// The lock covers cache references only. Decoding remains on the source actor.
final class ComicImageCache<Image: Sendable>: @unchecked Sendable {
    private struct Limits {
        let pages: Int
        let bytes: Int

        init(pages: Int, mebibytes: Int) {
            self.pages = pages
            self.bytes = mebibytes * 1024 * 1024
        }
    }

    private let lock = NSLock()
    private var limits: Limits
    private let normalLimits: Limits
    private var entries: [(key: String, image: Image, bytes: Int, native: Bool)] = []
    private var totalBytes = 0

    init(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
        // iOS can report less physical RAM than the advertised 6 GB or 4 GB.
        if physicalMemory >= 7_300_000_000 { limits = Limits(pages: 16, mebibytes: 512) }
        else if physicalMemory >= 5_500_000_000 { limits = Limits(pages: 12, mebibytes: 384) }
        else if physicalMemory >= 3_500_000_000 { limits = Limits(pages: 8, mebibytes: 224) }
        else { limits = Limits(pages: 4, mebibytes: 128) }
        normalLimits = limits
    }

    // Leave room for the visible page and one page of backtracking. Estimate
    // decoded cost from the largest recent image, not the compressed CBZ size.
    var readAhead: Int {
        lock.withLock {
            guard limits.pages > 2 else { return 0 }
            let cost = entries.map(\.bytes).max() ?? (32 << 20)
            return max(1, min(limits.pages / 2, limits.bytes / cost - 2, 6))
        }
    }

    func image(for key: String) -> Image? {
        lock.withLock {
            guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.image
        }
    }

    func insert(_ image: Image, for key: String, bytes: Int, nativePage: Bool = false) {
        lock.withLock {
            if let old = entries.firstIndex(where: { $0.key == key }) {
                totalBytes -= entries.remove(at: old).bytes
            }
            guard bytes > 0, bytes <= min(limits.bytes, (nativePage ? 160 : 96) * 1024 * 1024) else { return }
            if nativePage {
                while entries.filter({ $0.native }).count >= 2,
                      let oldest = entries.firstIndex(where: { $0.native }) {
                    totalBytes -= entries.remove(at: oldest).bytes
                }
            }
            entries.append((key, image, bytes, nativePage))
            totalBytes += bytes
            while entries.count > limits.pages || totalBytes > limits.bytes {
                totalBytes -= entries.removeFirst().bytes
            }
        }
    }

    func restoreLimits() {
        lock.withLock { limits = normalLimits }
    }

    func handleMemoryWarning() {
        lock.withLock {
            entries.removeAll()
            totalBytes = 0
            limits = Limits(pages: 2, mebibytes: 64)
        }
    }
}

/// A workspace name belongs to one PDF for its entire lifetime. Register the
/// random name before creating it so even a concurrent cleanup cannot claim it.
/// Using the name avoids comparing /private/var and /var aliases of tmp.
final class OnlinePDFFolder: Sendable {
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var names: Set<String> = []

        func reserve() -> String {
            lock.lock()
            defer { lock.unlock() }
            while true {
                let name = "OnlinePDF-" + UUID().uuidString
                if names.insert(name).inserted { return name }
            }
        }

        func release(_ name: String) {
            lock.lock()
            defer { lock.unlock() }
            names.remove(name)
        }

        func contains(_ name: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return names.contains(name)
        }
    }

    private static let active = Registry()
    let url: URL

    init(in temporary: URL = FileManager.default.temporaryDirectory) throws {
        let name = Self.active.reserve()
        let target = temporary.appending(path: name, directoryHint: .isDirectory)
        do { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) }
        catch { Self.active.release(name); throw error }
        url = target
    }

    static func isActive(_ folder: URL) -> Bool {
        active.contains(folder.lastPathComponent)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
        Self.active.release(url.lastPathComponent)
    }
}

struct ReadingSearchHit: Identifiable, Sendable {
    let unit: Int
    let offset: Int
    let title: String
    let snippet: String
    var id: String { "\(unit):\(offset)" }
}

struct ReadingSearchCursor: Sendable {
    var unit = 0
    var offset = 0

    static func search(_ term: String, from cursor: Self, count: Int, limit: Int = 24,
                       source: (Int) -> (String, String)) throws -> (items: [ReadingSearchHit], next: Self?) {
        guard !term.isEmpty, cursor.unit >= 0, cursor.unit < count else { return ([], nil) }
        let size = min(48, max(1, limit))
        var result: [ReadingSearchHit] = []
        for unit in cursor.unit..<count {
            try Task.checkCancellation()
            let (title, text) = source(unit)
            let value = text as NSString
            var index = unit == cursor.unit ? max(0, cursor.offset) : 0
            while index < value.length {
                let range = value.range(of: term, options: [.caseInsensitive, .widthInsensitive],
                                        range: NSRange(location: index, length: value.length - index))
                guard range.location != NSNotFound, range.length > 0 else { break }
                if result.count == size { return (result, Self(unit: unit, offset: range.location)) }
                let start = max(0, range.location - 18)
                let end = min(value.length, NSMaxRange(range) + 34)
                let bounds = value.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
                result.append(ReadingSearchHit(unit: unit, offset: range.location, title: title,
                                               snippet: value.substring(with: bounds).replacingOccurrences(of: "\n", with: " ")))
                index = NSMaxRange(range)
            }
        }
        return (result, nil)
    }

    static func speechRange(_ text: String, offset: Int) -> NSRange? {
        let value = text as NSString
        guard offset >= 0, offset < value.length else { return nil }
        let end = min(value.length, offset + 180)
        let range = NSRange(location: offset, length: end - offset)
        let stop = value.rangeOfCharacter(from: CharacterSet(charactersIn: "。！？；\n!?"), options: [], range: range)
        let length = stop.location == NSNotFound ? range.length : NSMaxRange(stop) - offset
        return value.rangeOfComposedCharacterSequences(for: NSRange(location: offset, length: length))
    }
}

// Layout in points, independent of the frame rate and playback speed.
// Every comment moves at the same speed so long lines cannot be overtaken.
struct DanmakuPlan {
    static func visibleFrame(_ page: CGRect, in viewport: CGSize) -> CGRect? {
        let frame = page.intersection(CGRect(origin: .zero, size: viewport))
        guard !frame.isNull, frame.width > 0, frame.height >= 44 else { return nil }
        return frame
    }

    // Only reserve a lane when a comment is about to enter. A change in
    // visible page height affects future starts, never a line already moving.
    private var next = (0..<7).map { Double($0) * 21 }
    private(set) var end: Double = 0

    struct Slot {
        let lane: Int
        let start: Double
    }

    func slot(lanes: Int, distance: Double) -> Slot {
        let count = min(next.count, max(1, lanes))
        let lane = (0..<count).min { next[$0] < next[$1] } ?? 0
        return Slot(lane: lane, start: max(distance, next[lane]))
    }

    mutating func reserve(_ slot: Slot, width: Double, viewport: Double) -> Double {
        let tail = slot.start + width
        next[slot.lane] = tail + 36
        let exit = tail + viewport
        end = max(end, exit)
        return exit
    }

    static func velocity(viewport: Double) -> Double {
        min(160, max(72, viewport / 5.5))
    }

    static func fontSize(_ level: Int) -> Double {
        [12.0, 14, 16, 19, 22][min(4, max(0, level))]
    }

    static func multiplier(_ level: Int) -> Double {
        [0.5, 0.75, 1.0, 1.25, 1.5][min(4, max(0, level))]
    }
}
