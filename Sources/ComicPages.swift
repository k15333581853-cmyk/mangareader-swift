import Foundation
#if os(iOS)
import os
#endif

struct NativePageBudget: Sendable {
    static var headroom: Int {
        #if os(iOS) && !targetEnvironment(simulator)
        return Int(clamping: os_proc_available_memory())
        #else
        return Int(ProcessInfo.processInfo.physicalMemory / 3)
        #endif
    }

    let bytes: Int
    let rows: Int
    init(physical: UInt64 = ProcessInfo.processInfo.physicalMemory,
         available: Int = Self.headroom, pressure: Bool = false) {
        let affordable = min(Int(physical / 64), available / 6)
        bytes = max(4 << 20, min(affordable, (pressure ? 16 : 96) << 20))
        rows = bytes >= 64 << 20 ? 128 : bytes >= 32 << 20 ? 64 : 32
    }

    func step(width: Int, height: Int) -> Int? {
        guard (1...65535).contains(width), (1...65535).contains(height) else { return nil }
        return (1...16).first { s in
            let columns = (width + s - 1) / s
            let lines = (height + s - 1) / s
            return columns * lines * 4 <= bytes
        }
    }
}

enum ComicResolution: Int, CaseIterable, Sendable {
    case automatic = 0, screen = -1, original = -2, w1080 = 1080, w1440 = 1440, w2160 = 2160, w3200 = 3200

    var label: String {
        switch self {
        case .automatic: "自动"
        case .screen: "清晰"
        case .original: "原画"
        default: String(rawValue)
        }
    }
    var isPreset: Bool { rawValue <= 0 }
    static var originalPixelLimit: Int {
        // Whole-image fallback for PDF, PNG, progressive or transformed JPEG.
        let physical = Int(ProcessInfo.processInfo.physicalMemory / 32)
        return max(4 << 20, min(physical, NativePageBudget.headroom / 4, 192 << 20)) / 4
    }

    func applied(to kind: ComicKind, bookMode: Bool) -> Self {
        guard !bookMode else { return .automatic }
        return kind == .archive || kind == .images || (kind == .pdf && isPreset) ? self : .automatic
    }
}

struct ComicRasterFile: Hashable, Sendable {
    let url: URL
    let inode: UInt64
    let bytes: Int
    let modified: Date

    init?(_ url: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let number = attrs[.systemFileNumber] as? NSNumber,
              let size = attrs[.size] as? NSNumber, size.intValue > 0,
              let date = attrs[.modificationDate] as? Date else { return nil }
        self.url = url
        inode = number.uint64Value
        bytes = size.intValue
        modified = date
    }

    // Re-read the file identity on reuse because storage cleanup can remove a
    // generated PNG, and rebuilding it replaces the file at the same URL.
    func decoded<Image: Sendable>(maximum: Int, resolution: ComicResolution = .automatic, cache: ComicImageCache<Image>,
                                  read: (URL) -> (image: Image, bytes: Int)?) throws -> Image? {
        try Task.checkCancellation()
        guard let current = Self(url) else { return nil }
        let cacheKey = current.key(for: maximum, resolution: resolution)
        if let hit = cache.image(for: cacheKey) { return hit }
        guard let result = read(url), Self(url) == current else { return nil }
        try Task.checkCancellation()
        cache.insert(result.image, for: cacheKey, bytes: result.bytes)
        return result.image
    }

    func key(for maxPixel: Int, resolution: ComicResolution) -> String {
        "enhanced|\(url.absoluteString)|\(inode)|\(bytes)|\(modified.timeIntervalSinceReferenceDate.bitPattern)|\(maxPixel)|\(resolution.rawValue)"
    }
}

struct ComicRasterBudget: Hashable, Sendable {
    let vertical: Bool
    let lowMemory: Bool
    var resolution: ComicResolution = .automatic
    var originalEdge: Int {
        if lowMemory { return 1700 }
        if resolution == .original { return 16_000 }
        return vertical || resolution != .automatic ? 6000 : 3200
    }
    var enhancedEdge: Int { lowMemory ? 1700 : 16000 }

    // Size whole-page ImageIO fallbacks independently from the streaming decoder.
    static func edge(width: Int, height: Int, maximum: Int, displayWidth: Int? = nil,
                     resolution: ComicResolution = .automatic) -> Int {
        guard width > 0, height > 0 else { return maximum }
        // Only automatic strip sizing needs an oversampling margin.
        let target: Double?
        switch resolution {
        case .automatic: target = displayWidth.map { Double(max(1, $0)) * 1.125 }
        case .screen: target = displayWidth.map { Double(max(1, $0)) }
        case .original: target = nil
        default: target = Double(resolution.rawValue)
        }
        let fit = target.map { $0 / Double(width) } ?? 1
        let limit = resolution == .original ? ComicResolution.originalPixelLimit : 20_000_000
        let factor = min(1, fit, sqrt(Double(limit) / (Double(width) * Double(height))))
        return min(maximum, max(1, Int((Double(max(width, height)) * factor).rounded(.down))))
    }
}

#if !COMIC_RASTER_CHECK
import CoreGraphics
import ImageIO
import PDFKit
import ReaderJPEG

struct ComicFrame: @unchecked Sendable {
    let image: CGImage
    var jpeg: NativeJPEG? = nil
    var width: Int { jpeg?.width ?? image.width }
    var height: Int { jpeg?.height ?? image.height }
    var bytes: Int { image.bytesPerRow * image.height + (jpeg?.data.count ?? 0) }
}

// The mapped source and metadata are immutable. Each region owns its decoder.
final class NativeJPEG: @unchecked Sendable {
    let data: Data
    let width: Int
    let height: Int
    let pressure: Bool

    init?(_ data: Data, pressure: Bool) {
        guard data.starts(with: [0xff, 0xd8]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...65535).contains(w), (1...65535).contains(h),
              (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1 else { return nil }
        if let profile = props[kCGImagePropertyProfileName] as? String,
           !profile.localizedCaseInsensitiveContains("srgb") { return nil }
        self.data = data
        width = w
        height = h
        self.pressure = pressure
    }

    func render(x: Int, y: Int, w: Int, h: Int, step: Int, rows: Int) -> CGImage? {
        guard !Task.isCancelled, x >= 0, y >= 0, w > 0, h > 0, w <= width - x, h <= height - y,
              (1...16).contains(step), (step...128).contains(rows) else { return nil }
        let columns = (w + step - 1) / step
        let lines = (h + step - 1) / step
        let size = columns * lines * 4
        guard size <= 96 << 20, let surface = NSMutableData(length: size) else { return nil }
        let decoded = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            rj_render(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, Int32(width), Int32(height),
                      Int32(x), Int32(y), Int32(w), Int32(h), Int32(step), Int32(rows),
                      surface.mutableBytes.assumingMemoryBound(to: UInt8.self), size,
                      { Task.isCancelled ? 1 : 0 })
        }
        guard decoded == 1, !Task.isCancelled, let provider = CGDataProvider(data: surface as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: columns, height: lines, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: columns * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

import os

private let comicLog = OSLog(subsystem: "MangaReader", category: .pointsOfInterest)
private func timedRaster<T>(_ name: StaticString, _ work: () throws -> T) rethrows -> T {
    let id = OSSignpostID(log: comicLog)
    os_signpost(.begin, log: comicLog, name: name, signpostID: id)
    defer { os_signpost(.end, log: comicLog, name: name, signpostID: id) }
    return try work()
}
import UniformTypeIdentifiers

struct ComicRasterRequest: Hashable, Sendable {
    let enhanced: ComicRasterFile?
    let budget: ComicRasterBudget
    // Physical screen width matters for the clear preset even in paged mode.
    let pdfWidth: Int?
    let smoothing: SmoothingLevel
    let protectText: Bool

    init(enhanced: ComicRasterFile?, budget: ComicRasterBudget, pdfWidth: Int?,
         smoothing: SmoothingLevel, protectText: Bool) {
        self.enhanced = enhanced
        self.budget = budget
        self.pdfWidth = budget.resolution == .automatic || budget.resolution == .screen ? pdfWidth : nil
        self.smoothing = budget.resolution == .original ? .off : smoothing
        self.protectText = protectText
    }
}

actor ComicPages {
    private let chapter: ChapterReference
    private var archive: ComicArchive?
    private var pdf: PDFDocument?
    private var prepared: [ComicPage]?
    private let recentImages: ComicImageCache<ComicFrame>
    private let namespace = UUID().uuidString

    init(_ chapter: ChapterReference, cache: ComicImageCache<ComicFrame> = ComicImageCache<ComicFrame>()) {
        self.chapter = chapter
        recentImages = cache
    }

    func pdfDocument(_ index: Int) async throws -> PDFDocument {
        guard chapter.url.isFileURL, let document = PDFDocument(url: chapter.url) else { throw ComicError.unreadablePDF }
        return document
    }

    func list() async throws -> [ComicPage] {
        if let prepared { return prepared }
        guard chapter.url.isFileURL else { throw ComicError.missingFile }
        guard FileManager.default.fileExists(atPath: chapter.url.path) else { throw ComicError.missingFile }
        let result: [ComicPage]
        switch chapter.kind {
        case .archive:
            let zip = try ComicArchive(url: chapter.url)
            archive = zip
            result = zip.pages
        case .images:
            let paths = try Self.imageFiles(in: chapter.url).filter { !ComicKind.isCover($0) }
            result = ComicPage.sorted(paths)
        case .pdf:
            guard let document = PDFDocument(url: chapter.url) else { throw ComicError.unreadablePDF }
            guard !document.isLocked else { throw ComicError.lockedPDF }
            pdf = document
            result = (0..<document.pageCount).map { ComicPage(id: String($0), label: String($0 + 1)) }
        case .folder:
            throw ComicError.emptyChapter
        }
        guard !result.isEmpty else { throw ComicError.emptyChapter }
        prepared = result
        return result
    }

    func image(_ page: ComicPage, maxPixel: Int, pdfDisplayWidth: Int? = nil,
               resolution: ComicResolution = .automatic, smoothing: SmoothingLevel = .off, protectText: Bool = true) async throws -> CGImage {
        try await frame(page, maxPixel: maxPixel, pdfDisplayWidth: pdfDisplayWidth,
                        resolution: resolution, smoothing: smoothing, protectText: protectText).image
    }

    private func nativeFrame(_ page: ComicPage, pressure: Bool) throws -> ComicFrame? {
        guard ["jpg", "jpeg", "jpe"].contains((page.id as NSString).pathExtension.lowercased()) else { return nil }
        let data: Data
        switch chapter.kind {
        case .archive:
            if archive == nil { archive = try ComicArchive(url: chapter.url) }
            guard let archive else { throw ComicError.invalidArchive }
            data = try archive.read(page)
        case .images:
            let url = chapter.url.appending(path: page.id)
            guard let file = ComicRasterFile(url), file.bytes <= 48 << 20 else { return nil }
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        default: return nil
        }
        try Task.checkCancellation()
        let budget = NativePageBudget(pressure: pressure)
        guard let source = NativeJPEG(data, pressure: pressure),
              let step = budget.step(width: source.width, height: source.height),
              let display = source.render(x: 0, y: 0, w: source.width, h: source.height,
                                          step: step, rows: budget.rows) else { return nil }
        return ComicFrame(image: display, jpeg: source)
    }

    private func frame(_ page: ComicPage, maxPixel: Int, pdfDisplayWidth: Int?,
                       resolution: ComicResolution, smoothing: SmoothingLevel, protectText: Bool) async throws -> ComicFrame {
        try Task.checkCancellation()
        let key = imageKey(page, maxPixel: maxPixel, pdfDisplayWidth: pdfDisplayWidth, resolution: resolution,
                           smoothing: smoothing, protectText: protectText)
        if let cached = recentImages.image(for: key) { return cached }
        if resolution == .original, chapter.kind != .pdf {
            let native = try timedRaster("JPEG scanlines") {
                try nativeFrame(page, pressure: maxPixel == 1700)
            }
            try Task.checkCancellation()
            if let native {
                recentImages.insert(native, for: key, bytes: native.bytes, nativePage: true)
                return native
            }
        }
        let original: CGImage
        if chapter.kind == .pdf {
            let pdfPage = try await loadPDFPage(page)
            try Task.checkCancellation()
            // A foreground read can finish while a prefetch awaits the same PDF resources.
            original = try renderPDFPage(pdfPage, maxPixel: maxPixel,
                                         pixelBudget: resolution == .original ? ComicResolution.originalPixelLimit :
                                            (resolution == .screen ? 20_000_000 : (pdfDisplayWidth == nil ? nil : 8_000_000)),
                                         pdfDisplayWidth: pdfDisplayWidth, resolution: resolution, smoothing: smoothing)
        } else {
            let input = try timedRaster("Comic extract") { try imageSource(page) }
            original = try timedRaster("Comic decode") {
                try Self.displayThumbnail(input, maximum: maxPixel, displayWidth: pdfDisplayWidth, resolution: resolution)
            }
        }
        let result = try timedRaster("Comic smoothing") {
            try PageSmoothing.render(original, level: smoothing, protectText: protectText)
        }
        try Task.checkCancellation()
        let rendered = ComicFrame(image: result)
        if maxPixel <= 6000 || resolution == .original {
            recentImages.insert(rendered, for: key, bytes: rendered.bytes,
                                nativePage: resolution == .original)
        }
        return rendered
    }

    private nonisolated func imageKey(_ page: ComicPage, maxPixel: Int, pdfDisplayWidth: Int?,
                                      resolution: ComicResolution, smoothing: SmoothingLevel, protectText: Bool) -> String {
        "\(namespace)|\(page.id)|\(maxPixel)|\(pdfDisplayWidth ?? 0)|\(resolution.rawValue)|\(smoothing.rawValue)|\(protectText)"
    }

    nonisolated func cachedDisplayImage(_ page: ComicPage, request: ComicRasterRequest) -> ComicFrame? {
        if let file = request.enhanced, ComicRasterFile(file.url) == file,
           let hit = recentImages.image(for: file.key(for: request.budget.enhancedEdge, resolution: request.budget.resolution)) { return hit }
        return recentImages.image(for: imageKey(page, maxPixel: request.budget.originalEdge,
                                                pdfDisplayWidth: request.pdfWidth, resolution: request.budget.resolution,
                                                smoothing: request.smoothing,
                                                protectText: request.protectText))
    }

    private struct Load: Hashable {
        let pageID: String
        let request: ComicRasterRequest
    }
    private var decoding: [Load: Task<ComicFrame, Error>] = [:]

    func displayImage(_ page: ComicPage, request: ComicRasterRequest) async throws -> ComicFrame {
        try Task.checkCancellation()
        if request.enhanced == nil, let hit = cachedDisplayImage(page, request: request) {
            os_signpost(.event, log: comicLog, name: "Comic cache hit")
            return hit
        }
        // A disappearing row or advancing prefetch window must not discard
        // work that the next visible row is about to request. Only the
        // current page survives cancellation, never a whole batch.
        let key = Load(pageID: page.id, request: request)
        if let running = decoding[key] { return try await running.value }
        let work = Task { try await self.decode(page, request: request) }
        decoding[key] = work
        defer { decoding[key] = nil }
        return try await work.value
    }

    private func decode(_ page: ComicPage, request: ComicRasterRequest) async throws -> ComicFrame {
        try Task.checkCancellation()
        let maximum = request.budget.enhancedEdge
        if let file = request.enhanced, let hit = try file.decoded(maximum: maximum, resolution: request.budget.resolution, cache: recentImages, read: { url in
            guard let input = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = try? Self.displayThumbnail(input, maximum: maximum, resolution: request.budget.resolution) else { return nil }
            return (ComicFrame(image: image), image.bytesPerRow * image.height)
        }) { return hit }
        try Task.checkCancellation()
        return try await frame(page, maxPixel: request.budget.originalEdge, pdfDisplayWidth: request.pdfWidth,
                               resolution: request.budget.resolution, smoothing: request.smoothing, protectText: request.protectText)
    }

    nonisolated var readAhead: Int { recentImages.readAhead }

    // Keep the lightweight page list for scrolling back. Reopen the local
    // container only if a discarded page is actually needed again.
    func releaseContainer() {
        archive = nil
        pdf = nil
    }

    func handleMemoryWarning() async {
        for work in decoding.values { work.cancel() }
        recentImages.handleMemoryWarning()
    }

    func imageForEnhancement(_ page: ComicPage, scale: EnhancementScale = .two, smoothing: SmoothingLevel = .off, protectText: Bool = true) async throws -> CGImage {
        if chapter.kind == .pdf {
            let pdfPage = try await loadPDFPage(page)
            let image = try renderPDFPage(pdfPage, maxPixel: 2000,
                                          pixelBudget: Int(Double(scale.inputPixelLimit) * 0.98), smoothing: smoothing)
            return try PageSmoothing.render(image, level: smoothing, protectText: protectText)
        }
        let source = try imageSource(page)
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let width = info?[kCGImagePropertyPixelWidth] as? Int,
              let height = info?[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else {
            throw ComicError.invalidImage
        }
        guard width <= scale.inputEdgeLimit, height <= scale.inputEdgeLimit,
              width * height <= scale.inputPixelLimit else { throw ComicError.remote(scale.limitDescription) }
        return try PageSmoothing.render(Self.thumbnail(from: source, maxPixel: max(width, height)), level: smoothing, protectText: protectText)
    }

    func cover(maxPixel: Int) async throws -> CGImage {
        _ = try await list()
        if chapter.kind == .archive, let cover = archive?.cover {
            if let image = try? await image(cover, maxPixel: maxPixel) { return image }
        }
        if chapter.kind == .images {
            let files = try Self.imageFiles(in: chapter.url)
            if let cover = files.sorted().first(where: { ComicKind.isCover($0) }),
               let image = try? await image(ComicPage(id: cover, label: ""), maxPixel: maxPixel) { return image }
        }
        guard let first = prepared?.first else { throw ComicError.emptyChapter }
        return try await image(first, maxPixel: maxPixel)
    }

    private func imageSource(_ page: ComicPage) throws -> CGImageSource {
        switch chapter.kind {
        case .images:
            let url = chapter.url.appending(path: page.id)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw ComicError.invalidImage }
            return source
        case .archive:
            if archive == nil { archive = try ComicArchive(url: chapter.url) }
            guard let archive, let source = CGImageSourceCreateWithData(try archive.read(page) as CFData, nil) else {
                throw ComicError.invalidArchive
            }
            return source
        default:
            throw ComicError.invalidImage
        }
    }

    private func loadPDFPage(_ page: ComicPage) async throws -> PDFPage {
        guard let index = Int(page.id) else { throw ComicError.invalidImage }
        if pdf == nil { pdf = PDFDocument(url: chapter.url) }
        guard let page = pdf?.page(at: index) else { throw ComicError.invalidImage }
        return page
    }

    private func renderPDFPage(_ page: PDFPage, maxPixel: Int, pixelBudget: Int? = nil,
                               pdfDisplayWidth: Int? = nil, resolution: ComicResolution = .automatic,
                               smoothing: SmoothingLevel) throws -> CGImage {
        let crop = page.bounds(for: .cropBox)
        let sideways = abs(page.rotation % 180) == 90
        let box = sideways ? CGSize(width: crop.height, height: crop.width) : crop.size
        guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { throw ComicError.invalidImage }
        // A vector page has no intrinsic pixel dimensions. Bound its raster
        // independently of the original-image setting for scanned pages.
        var renderEdge = min(maxPixel, 6000)
        if smoothing != .off || pdfDisplayWidth != nil || resolution == .original,
           let reference = page.pageRef, let native = PDFImageSampling.nativeEdge(reference),
           page.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            renderEdge = min(maxPixel, native)
        }
        var ratio = CGFloat(renderEdge) / max(box.width, box.height)
        if let pdfDisplayWidth {
            ratio = min(ratio, CGFloat(pdfDisplayWidth) / box.width)
        }
        if let pixelBudget {
            ratio = min(ratio, sqrt(CGFloat(pixelBudget) / (box.width * box.height)))
        }
        guard ratio.isFinite, ratio > 0 else { throw ComicError.invalidImage }
        let size = CGSize(width: max(1, box.width * ratio), height: max(1, box.height * ratio))
        if let scannedPage = page.pageRef, page.annotations.isEmpty {
            // Render directly into the target pixel rectangle for both paged
            // and strip views. PDFKit thumbnail sizes are in points and can
            // include padding. Keep PDFKit for pages with annotations.
            let width = Int(size.width.rounded()), height = Int(size.height.rounded())
            let canvas = CGRect(x: 0, y: 0, width: width, height: height)
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw ComicError.invalidImage
            }
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(canvas)
            context.concatenate(scannedPage.getDrawingTransform(.cropBox, rect: canvas, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(scannedPage)
            guard let image = context.makeImage() else { throw ComicError.invalidImage }
            return image
        }
        let thumbnail = page.thumbnail(of: size, for: .cropBox)
        guard let result = thumbnail.cgImage else { throw ComicError.invalidImage }
        return result
    }

    private static func imageFiles(in directory: URL) throws -> [String] {
        guard let entries = FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { throw ComicError.missingFile }
        var paths: [String] = []
        while let url = entries.nextObject() as? URL {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isRegularFile == true, values.isSymbolicLink != true, ComicKind.isImage(url.lastPathComponent) {
                paths.append(url.lastPathComponent)
            }
        }
        return paths
    }

    static func displayThumbnail(_ source: CGImageSource, maximum: Int, displayWidth: Int? = nil,
                                         resolution: ComicResolution = .automatic) throws -> CGImage {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            // Some decoders can create a thumbnail without separate size metadata.
            // A square at this edge still respects the 20 MP display budget.
            return try thumbnail(from: source, maxPixel: min(resolution.isPreset ? 4400 : resolution.rawValue, maximum))
        }
        let swapped = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        let edge = ComicRasterBudget.edge(width: swapped ? height : width, height: swapped ? width : height,
                                          maximum: maximum, displayWidth: displayWidth, resolution: resolution)
        return try thumbnail(from: source, maxPixel: edge)
    }

    static func thumbnail(from source: CGImageSource, maxPixel: Int) throws -> CGImage {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { throw ComicError.invalidImage }
        return image
    }
}
#endif
