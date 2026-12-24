import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@main enum PageTurnPlanCheck {
    private static func checkEPUBResume() {
        let second = EPUBPageAnchor(start: 1.0 / 7)
        let initial = second.landing(end: 2.0 / 7, scroll: false)
        // The image can add a column after the first layout. An exact 1/7
        // would have rounded down to page one while there were six columns.
        precondition(Int(second.start * 6) == 0 && Int(initial * 6) == 1 && Int(initial * 7) == 1)
        precondition(second.landing(end: 2.0 / 7, scroll: true) == second.start)
        precondition(second.retry(pageCount: 7, scroll: true) == second.start)
        for count in 1...128 {
            for i in 0..<count {
                let x = Double(i) / Double(count), y = Double(i + 1) / Double(count)
                let anchor = EPUBPageAnchor(start: x)
                precondition(anchor.isVisible(in: x...y))
                if i > 0 { precondition(!anchor.isVisible(in: (Double(i - 1) / Double(count))...x)) }
                precondition(Int(anchor.landing(end: y, scroll: false) * Double(count)) == i)
                precondition(Int(anchor.retry(pageCount: count, scroll: false) * Double(count)) == i)
            }
        }
        print("PASS: EPUB resume across temporary layouts, page boundaries, retries and scroll offsets")
    }

    private static func checkDanmaku() {
        precondition(DanmakuPlan.fontSize(2) == 16 && DanmakuPlan.multiplier(2) == 1)
        precondition(DanmakuPlan.multiplier(-1) == 0.5 && DanmakuPlan.multiplier(100) == 1.5)
        let widths = (0..<140).map { Double(8 + $0 * 97 % 1400) }
        for count in 1...7 {
            for width in [320.0, 430.0, 744.0, 1194.0] {
                var layout = DanmakuPlan()
                var next = Array(repeating: 0.0, count: count)
                var lastStart = 0.0
                var lastExit = 0.0
                for textWidth in widths {
                    let entry = layout.slot(lanes: count, distance: 0)
                    precondition(entry.start >= lastStart && entry.start >= next[entry.lane])
                    let exit = layout.reserve(entry, width: textWidth, viewport: width)
                    precondition(abs(exit - entry.start - textWidth - width) < 0.001)
                    lastExit = max(lastExit, exit)
                    next[entry.lane] = entry.start + textWidth + 36
                    lastStart = entry.start
                }
                precondition(next.allSatisfy { $0 > 0 } && layout.end == lastExit)
            }
        }
        var changing = DanmakuPlan()
        let first = changing.slot(lanes: 7, distance: 0)
        let exit = changing.reserve(first, width: 180, viewport: 390)
        precondition(changing.slot(lanes: 1, distance: 50).start == 216)
        let expanded = changing.slot(lanes: 7, distance: 90)
        precondition(expanded.lane == 1 && expanded.start == 90)
        precondition(changing.slot(lanes: 1, distance: 260).start == 260 && changing.end == exit)
        precondition(DanmakuPlan.velocity(viewport: 390) == 72 && DanmakuPlan.velocity(viewport: 1194) == 160)
        print("PASS: danmaku font, speed, 1–7 lanes, no collisions and full offscreen exit")
    }

    private static func checkPageCache() {
        let mib = 1024 * 1024
        let devices: [(UInt64, Int, Int)] = [
            (3_000_000_000, 4, 128), (3_499_999_999, 4, 128), (3_500_000_000, 8, 224),
            (4_000_000_000, 8, 224), (5_499_999_999, 8, 224), (5_500_000_000, 12, 384),
            (6_000_000_000, 12, 384), (7_300_000_000, 16, 512), (12_000_000_000, 16, 512)
        ]
        for (ram, count, megabytes) in devices {
            let cache = ComicImageCache<Int>(physicalMemory: ram)
            for id in 0..<count { cache.insert(id, for: String(id), bytes: mib) }
            precondition(cache.image(for: "0") == 0)
            cache.insert(count, for: "next", bytes: mib)
            precondition(cache.image(for: "0") == 0 && cache.image(for: "1") == nil)
            let images = ComicImageCache<Int>(physicalMemory: ram)
            for id in 0..<count { images.insert(id, for: String(id), bytes: megabytes * mib / count) }
            // A one-byte increase on replacement must evict the oldest other image.
            images.insert(99, for: "0", bytes: megabytes * mib / count + 1)
            precondition(images.image(for: "0") == 99 && images.image(for: "1") == nil)
            precondition(images.readAhead == min(count / 2, count - 3, 6))
            images.insert(33, for: "big", bytes: 80 * mib)
            precondition(images.readAhead == max(1, megabytes / 80 - 2))
            images.handleMemoryWarning()
            precondition(images.readAhead == 0)
            precondition(images.image(for: "0") == nil)
            images.insert(1, for: "large", bytes: 64 * mib + 1)
            precondition(images.image(for: "large") == nil)
            for id in 0...2 { images.insert(id, for: String(id), bytes: 32 * mib) }
            precondition(images.image(for: "0") == nil && images.image(for: "1") == 1 && images.image(for: "2") == 2)
            images.insert(0, for: "0", bytes: 40 * mib)
            precondition(images.image(for: "1") == nil && images.image(for: "2") == nil && images.image(for: "0") == 0)
        }
        let originals = ComicImageCache<Int>(physicalMemory: 6_000_000_000)
        for index in 1...3 { originals.insert(index, for: String(index), bytes: 70 * mib, nativePage: true) }
        precondition(originals.image(for: "1") == nil && originals.image(for: "2") == 2)
        originals.handleMemoryWarning()
        precondition(originals.image(for: "3") == nil && originals.readAhead == 0)
        originals.restoreLimits()
        precondition(originals.readAhead > 0)
        print("PASS: adaptive comic cache RAM tiers, backscroll reuse, byte limits, replacement and memory pressure")
    }

    #if COMIC_RASTER_CHECK
    private static func checkComicResolution() {
        let normal = NativePageBudget(physical: 6_000_000_000, available: 900 << 20)
        let tight = NativePageBudget(physical: 6_000_000_000, available: 96 << 20)
        let warning = NativePageBudget(physical: 6_000_000_000, available: 900 << 20, pressure: true)
        precondition(normal.step(width: 6400, height: 10160) == 2 && normal.rows == 128)
        precondition(tight.step(width: 6400, height: 10160) == 4 && tight.rows == 32)
        precondition(warning.step(width: 6400, height: 10160) == 4 && warning.rows == 32)
        precondition(warning.step(width: 1400, height: 2400) == 1)
        precondition(normal.step(width: .max, height: 2) == nil && normal.step(width: 0, height: 1) == nil)
        let native = ComicRasterBudget(vertical: false, lowMemory: false, resolution: .original)
        precondition(ComicResolution.screen.applied(to: .pdf, bookMode: false) == .screen)
        precondition(ComicResolution.original.applied(to: .pdf, bookMode: false) == .original)
        let full = ComicRasterBudget.edge(width: 4800, height: 7624, maximum: native.originalEdge,
                                          displayWidth: 1280, resolution: .original)
        precondition(full == 7624 || ComicResolution.originalPixelLimit < 36_595_200)
        precondition(ComicRasterBudget.edge(width: 4800, height: 7624, maximum: 6000,
                                             displayWidth: 1280, resolution: .screen) == 2033)
        precondition(ComicRasterBudget.edge(width: 800, height: 1200, maximum: 6000,
                                             displayWidth: 1280, resolution: .screen) == 1200)
        let expected: [ComicResolution: Int] = [.w1080: 1714, .w1440: 2286, .w2160: 3429, .w3200: 5080]
        for (resolution, edge) in expected {
            let budget = ComicRasterBudget(vertical: true, lowMemory: false, resolution: resolution)
            for viewport in [nil, 900, 1280, 3000] as [Int?] {
                precondition(ComicRasterBudget.edge(width: 3200, height: 5080, maximum: budget.originalEdge,
                                                    displayWidth: viewport, resolution: resolution) == edge)
            }
            precondition(resolution.applied(to: .images, bookMode: false) == resolution)
            precondition(resolution.applied(to: .archive, bookMode: false) == resolution)
            precondition(resolution.applied(to: .pdf, bookMode: false) == .automatic)
            precondition(resolution.applied(to: .archive, bookMode: true) == .automatic)
        }
        let paged = ComicRasterBudget(vertical: false, lowMemory: false, resolution: .w3200)
        precondition(ComicRasterBudget.edge(width: 3200, height: 5080, maximum: paged.originalEdge, resolution: .w3200) == 5080)
        precondition(ComicRasterBudget.edge(width: 400, height: 600, maximum: 6000, resolution: .w1440) == 600)
        precondition(ComicRasterBudget.edge(width: 8000, height: 4000, maximum: 6000, resolution: .w1440) == 1440)
        precondition(ComicRasterBudget.edge(width: 3200, height: 5080, maximum: 1700, resolution: .w3200) == 1700)
        precondition(ComicRasterBudget.edge(width: 3200, height: 60000, maximum: 6000, resolution: .w3200) == 6000)
        precondition(ComicRasterBudget.edge(width: 3200, height: 8000, maximum: 16000, resolution: .w3200) == 7071)
        print("PASS: fixed comic widths, rotation, paged and strip sizing, smaller sources, PDF and book isolation, memory caps")
    }

    private static func checkEnhancedPages() throws {
        let normal = ComicRasterBudget(vertical: true, lowMemory: false)
        precondition(ComicRasterBudget.edge(width: 4000, height: 8000, maximum: 6000, displayWidth: 1280) == 2880)
        precondition(ComicRasterBudget.edge(width: 8000, height: 4000, maximum: 6000, displayWidth: 1280) == 1440)
        precondition(ComicRasterBudget.edge(width: 400, height: 600, maximum: 6000, displayWidth: 1280) == 600)
        precondition(ComicRasterBudget.edge(width: 3000, height: 40000, maximum: 1700, displayWidth: 1280) == 1700)
        precondition(ComicRasterBudget.edge(width: 4000, height: 8000, maximum: 6000, displayWidth: 3000) == 6000)
        let reduced = ComicRasterBudget(vertical: true, lowMemory: true)
        precondition(normal.originalEdge == 6000 && normal.enhancedEdge == 16000)
        precondition(reduced.originalEdge == 1700 && reduced.enhancedEdge == 1700)
        precondition(ComicRasterBudget.edge(width: 4000, height: 8000, maximum: normal.enhancedEdge) == 6324)
        precondition(ComicRasterBudget.edge(width: 4000, height: 8000, maximum: reduced.enhancedEdge) == 1700)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("enhanced.png")
        try Data([1]).write(to: url)
        let file = ComicRasterFile(url)!
        let keys = ComicResolution.allCases.map { file.key(for: 16000, resolution: $0) }
        precondition(Set(keys).count == keys.count)
        let cache = ComicImageCache<UInt8>(physicalMemory: 6_000_000_000)
        var reads = 0
        func load(_ edge: Int) throws -> UInt8? {
            try file.decoded(maximum: edge, cache: cache) { url in
                reads += 1
                guard let value = (try? Data(contentsOf: url))?.first, value > 0 else { return nil }
                return (value, 1)
            }
        }
        let first = try load(normal.enhancedEdge)
        let back = try load(normal.enhancedEdge)
        precondition(first == 1 && back == 1 && reads == 1)
        cache.handleMemoryWarning()
        let smaller = try load(reduced.enhancedEdge)
        let smallerAgain = try load(reduced.enhancedEdge)
        precondition(smaller == 1 && smallerAgain == 1 && reads == 2)
        try Data([2]).write(to: url, options: .atomic)
        let replaced = try load(reduced.enhancedEdge)
        precondition(replaced == 2 && reads == 3)
        try Data([0]).write(to: url, options: .atomic)
        let corrupt = try load(reduced.enhancedEdge)
        precondition(corrupt == nil && reads == 4)
        try FileManager.default.removeItem(at: url)
        let deleted = try load(normal.enhancedEdge)
        precondition(deleted == nil && reads == 4)
        print("PASS: enhanced page reuse, small memory-warning rasters, same-path replacement, corruption and removal")
    }
    #endif

    static func main() throws {
        checkEPUBResume()
        #if COMIC_RASTER_CHECK
        let viewport = CGSize(width: 390, height: 844)
        let upper = DanmakuPlan.visibleFrame(CGRect(x: 0, y: -300, width: 390, height: 620), in: viewport)
        let lower = DanmakuPlan.visibleFrame(CGRect(x: 0, y: 320, width: 390, height: 620), in: viewport)
        precondition(upper?.height == 320 && upper?.maxY == lower?.minY && lower?.height == 524)
        precondition(DanmakuPlan.visibleFrame(CGRect(x: 0, y: 940, width: 390, height: 600), in: viewport) == nil)
        checkComicResolution()
        try checkEnhancedPages()
        #endif
        checkDanmaku()
        checkPageCache()
        let body = "读书📚。再次读书！"
        let first = try ReadingSearchCursor.search("读书", from: .init(), count: 2, limit: 1) { ("第"+String($0), body) }
        let rest = try ReadingSearchCursor.search("读书", from: first.next!, count: 2) { ("第"+String($0), body) }
        precondition(first.items.count == 1 && rest.items.count == 3 && rest.next == nil)
        precondition(rest.items.first?.offset == 7 && rest.items.last?.unit == 1)
        let range = ReadingSearchCursor.speechRange(body, offset: 0)!
        precondition((body as NSString).substring(with: range) == "读书📚。")
        let boundary = String(repeating: "甲", count: 179) + "📚后续"
        precondition(ReadingSearchCursor.speechRange(boundary, offset: 0)?.length == 181)
        print("PASS: paged book search, UTF-16 positions and speech sentence boundaries")
        for style in ReadingStyle.allCases {
            let forward = style == .rightToLeft ? -1 : 1
            for x: CGFloat in [0, 0.12, 0.33, 0.379] {
                precondition(style.tapStep(at: x) == -forward)
                precondition(style.tapStep(at: 1 - x) == forward)
                for side in [x, 1 - x] {
                    let step = style.tapStep(at: side)
                    precondition(style.tapStep(at: side, comicMode: true) == (style == .vertical ? nil : step))
                    precondition(style.tapStep(at: side, comicMode: false) == step)
                }
            }
            for x: CGFloat in [0.38, 0.5, 0.62, .nan] {
                precondition(style.tapStep(at: x) == 0)
                precondition(style.tapStep(at: x, comicMode: true) == 0)
            }
            for sign: CGFloat in [-1, 1] {
                let expected: Int? = style == .vertical ? nil : (sign < 0 ? forward : -forward)
                precondition(style.swipeStep(dx: sign * 100, dy: 16, velocity: 0, width: 400) == expected)
                precondition(style.swipeStep(dx: sign * 20, dy: 0, velocity: sign * 600, width: 400) == expected)
                precondition(style.swipeStep(dx: sign * 20, dy: 0, velocity: 0, width: 400) == nil)
                precondition(style.swipeStep(dx: sign * 100, dy: 200, velocity: 0, width: 400) == nil)
            }
        }
        let originalRows = (0..<567).map { StripRow(0, $0) }
        var rows = originalRows
        for slot in 1...12 { rows.append(contentsOf: (0..<8).map { StripRow(slot, $0) }) }
        precondition(Array(rows.prefix(originalRows.count)) == originalRows)
        precondition(Set(rows.map(\.id)).count == rows.count)
        for row in rows.reversed() { precondition(StripRow(row.id) == row) }
        for id in ["", "0:1:3", "0:-1", "0:1#strip3"] { precondition(StripRow(id) == nil) }
        var window = StripWindow<Int>()
        window.append(198)
        for delta in 1...12 {
            window.prepend(198 - delta)
            window.append(198 + delta)
            rows.insert(contentsOf: (0..<8).map { StripRow(-delta, $0) }, at: 0)
            precondition(window.indices == -delta..<(delta + 1) && window[0] == 198)
        }
        precondition(Array(window) == Array(186...210))
        precondition(window[-1] == 197 && window[1] == 199)
        precondition(Array(rows[96..<(96 + originalRows.count)]) == originalRows)
        precondition(Set(rows.map(\.id)).count == rows.count)
        for row in rows { precondition(StripRow(row.id) == row) }
        for backwards in [false, true] {
            let edge = backwards ? -12 : 12
            func load(_ active: Int, _ distance: Int, low: Bool = false) -> Bool {
                StripRow.shouldLoadNeighbor(active: active, slots: window.indices, distance: distance,
                                            backwards: backwards, lowMemory: low)
            }
            precondition(load(edge, 0) && load(edge, 6) && !load(edge, 7))
            precondition(!load(0, 0) && !load(-edge, 0) && !load(edge, -1))
            precondition(load(edge, 1, low: true) && !load(edge, 2, low: true))
        }
        precondition(StripContinuation.pulledPastStart(dx: 1, dy: 42, offset: -80, start: -45, restoring: false))
        precondition(!StripContinuation.pulledPastStart(dx: 1, dy: -42, offset: -80, start: -45, restoring: false))
        precondition(!StripContinuation.pulledPastStart(dx: 1, dy: 42, offset: 50, start: -45, restoring: false))
        precondition(!StripContinuation.pulledPastStart(dx: 1, dy: 42, offset: -80, start: -45, restoring: true))
        print("PASS: open chapter 198, mount 197 and 199, preserve stable IDs across 25 chapters in both directions")
        precondition(shelfChapterCaption("CBZ 第001-073话") == "第 1–73 话")
        precondition(shelfChapterCaption("第659话 三一门的根.cbz") == "第 659 话 · 三一门的根")
        precondition(shelfChapterCaption("0419 404 王也重回武当山") == "第 404 话 · 王也重回武当山")
        precondition(shelfChapterCaption("第 1 话 050.pdf") == "第 1 话 · 050")
        precondition(shelfChapterCaption("28-雾中来信.zip") == "第 28 话 · 雾中来信")
        precondition(shelfChapterCaption("Vol.02 海上") == "第 2 卷 · 海上")
        precondition(shelfChapterCaption("第3卷") == "第 3 卷")
        precondition(shelfChapterCaption("Chapter 021 Arrival.cbz") == "第 21 话 · Arrival")
        precondition(shelfChapterCaption("CBZ 番外") == "番外")
        precondition(shelfChapterCaption("雪夜.cbz") == "雪夜")
        let group = ShelfChapterName("CBZ 第001-073话")
        precondition(ShelfChapterName("CBZ 第074-100话").follows(group))
        for other in ["CBZ 特别篇", "PDF 第074-100话", "CBZ 第050-100话", "第74卷", "其它作品"] {
            precondition(!ShelfChapterName(other).follows(group))
        }
        print("PASS: generic volume, range, extra, chapter and source index title formatting")
        precondition(StripContinuation.pulledPastEnd(dx: 2, dy: -45, offset: 705, end: 700, loaded: true, restoring: false))
        precondition(!StripContinuation.pulledPastEnd(dx: 2, dy: -45, offset: 697, end: 700, loaded: true, restoring: false))
        precondition(!StripContinuation.pulledPastEnd(dx: 30, dy: -24, offset: 720, end: 700, loaded: true, restoring: false))
        precondition(!StripContinuation.pulledPastEnd(dx: 0, dy: 42, offset: 720, end: 700, loaded: true, restoring: false))
        precondition(!StripContinuation.pulledPastEnd(dx: 0, dy: -42, offset: 720, end: 700, loaded: false, restoring: false))
        precondition(!StripContinuation.pulledPastEnd(dx: 0, dy: -42, offset: 720, end: 700, loaded: true, restoring: true))
        print("PASS: strip end release, loading, restoration and direction guards")
        print("PASS: ignored strip taps, middle controls, book taps, swipe direction and cancelled drags")
        for count in [1, 2, 3, 4, 8, 567] {
            for style in ReadingStyle.allCases where style != .vertical {
                for wide in [false, true] {
                    var position = 0
                    var seen = Set<Int>()
                    while true {
                        precondition(seen.insert(position).inserted, "Repeated leaf")
                        let visible = style.visiblePages(at: position, count: count, wide: wide)
                        precondition(!visible.isEmpty && visible.allSatisfy { (0..<count).contains($0) })
                        if let next = style.turn(from: position, count: count, wide: wide, forward: true) {
                            precondition(next > position)
                            precondition(style.turn(from: next, count: count, wide: wide, forward: false) == position)
                            position = next
                        } else { break }
                    }
                    precondition(style.turn(from: 0, count: count, wide: wide, forward: false) == nil)
                    precondition(style.turn(from: position, count: count, wide: wide, forward: true) == nil)
                }
            }
        }
        precondition(ReadingStyle.spreads.leaf(at: 2, count: 8, wide: true) == 1)
        precondition(ReadingStyle.spreads.turn(from: 2, count: 8, wide: true, forward: true) == 3)
        print("PASS: page-turn boundaries, spreads, odd final leaves and 567-page navigation")
    }
}
