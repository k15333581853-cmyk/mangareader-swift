import CoreGraphics
import CoreML
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

actor Enhancement {
    static let shared = Enhancement()
    private static let modelID = "waifu2x-up-anime-noise1-e04d3b26"
    private static let core = 142
    private static let border = 7
    private let modelURL: URL?
    private var model: MLModel?

    init(modelURL: URL? = nil) {
        self.modelURL = modelURL
    }

    nonisolated func cachedURL(chapter: ChapterReference, page: ComicPage, directory: URL, scale: EnhancementScale = .two, namespace: String = "", smoothing: SmoothingLevel = .off, protectText: Bool = false) -> URL {
        let source = chapter.kind == .images ? chapter.url.appending(path: page.id) : chapter.url
        let values = try? source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let date = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let baseKey = "\(chapter.id)|\(chapter.version)|\(page.id)|\(values?.fileSize ?? 0)|\(date)|\(Self.modelID)"
        let cacheKey = baseKey + (scale == .four ? "|4x" : "") + (namespace.isEmpty ? "" : "|" + namespace) + (smoothing == .off ? "" : "|smooth-v2-" + smoothing.rawValue) + (protectText ? "|text1" : "")
        let hash = SHA256.hash(data: Data(cacheKey.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(scale.rawValue)x", directoryHint: .isDirectory).appending(path: hash + ".png")
    }

    func render(source: CGImage, to destination: URL, scale: EnhancementScale = .two, protectText: Bool = false) throws {
        let width = source.width
        let height = source.height
        guard width > 0, height > 0, width <= scale.inputEdgeLimit, height <= scale.inputEdgeLimit,
              width * height <= scale.inputPixelLimit else {
            throw ComicError.remote(scale.limitDescription)
        }
        let files = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appending(path: "." + UUID().uuidString + ".png")
        defer { try? files.removeItem(at: temporary) }
        let model = try load()
        let inputSize = Self.core + 2 * Self.border
        let input = try MLMultiArray(shape: [3, NSNumber(value: inputSize), NSNumber(value: inputSize)], dataType: .float32)
        let feature = try MLDictionaryFeatureProvider(dictionary: ["input": MLFeatureValue(multiArray: input)])
        let pixels = try Self.rgba(source)
        let factor = scale.rawValue
        let tile = scale == .four ? Self.core / 2 : Self.core
        let outputWidth = width * factor
        let outputHeight = height * factor
        var output = Data(count: outputWidth * outputHeight * 4)
        try output.withUnsafeMutableBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { throw ComicError.invalidImage }
            for y in stride(from: 0, to: height, by: tile) {
                for x in stride(from: 0, to: width, by: tile) {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        // The 4× path composes two 2× predictions per tile. Its
                        // second-pass halo samples globally aligned intermediate
                        // pixels, without allocating a whole intermediate image.
                        let origin = scale == .four ? 4 : 0
                        Self.fill(input, pixels: pixels, width: width, height: height, x: x - origin, y: y - origin)
                        var prediction = try model.prediction(from: feature)
                        if scale == .four {
                            guard let first = prediction.featureValue(for: "conv7")?.multiArrayValue else { throw ComicError.modelUnavailable }
                            try Self.fillSecond(input, first: first, width: width, height: height, x: x, y: y)
                            try Task.checkCancellation()
                            prediction = try model.prediction(from: feature)
                        }
                        guard let result = prediction.featureValue(for: "conv7")?.multiArrayValue else {
                            throw ComicError.modelUnavailable
                        }
                        try Self.write(result, to: bytes, width: width, height: height, x: x, y: y, factor: factor, tile: tile)
                    }
                }
            }
        }
        try Task.checkCancellation()
        guard let provider = CGDataProvider(data: output as CFData),
              let image = CGImage(width: outputWidth, height: outputHeight, bitsPerComponent: 8,
                  bitsPerPixel: 32, bytesPerRow: outputWidth * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: Self.bitmapInfo, provider: provider, decode: nil,
                  shouldInterpolate: true, intent: .defaultIntent),
              let encoder = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ComicError.invalidImage
        }
        let finalImage = protectText ? try PageSmoothing.restoreText(original: source, processed: image) : image
        CGImageDestinationAddImage(encoder, finalImage, nil)
        guard CGImageDestinationFinalize(encoder) else { throw ComicError.invalidImage }
        try Task.checkCancellation()
        if !files.fileExists(atPath: destination.path) { try files.moveItem(at: temporary, to: destination) }
        Self.trimCache(directory: directory, preserving: destination)
    }

    func clearCache(directory: URL) throws {
        let files = FileManager.default
        if files.fileExists(atPath: directory.path) { try files.removeItem(at: directory) }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func load() throws -> MLModel {
        if let model { return model }
        guard let url = modelURL ?? Bundle.main.url(forResource: "Waifu2xAnime2x", withExtension: "mlmodelc") else {
            throw ComicError.modelUnavailable
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let loaded = try MLModel(contentsOf: url, configuration: configuration)
        model = loaded
        return loaded
    }

    private static let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        .union(.byteOrder32Big)

    private static func rgba(_ source: CGImage) throws -> Data {
        let width = source.width
        let height = source.height
        var pixels = Data(count: width * height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                           bitsPerComponent: 8, bytesPerRow: width * 4,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo.rawValue) else {
                throw ComicError.invalidImage
            }
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(rect)
            context.draw(source, in: rect)
        }
        return pixels
    }

    private static func fill(_ input: MLMultiArray, pixels: Data, width: Int, height: Int, x: Int, y: Int) {
        let inputSize = core + 2 * border
        let strides = input.strides.map(\.intValue)
        let tensor = input.dataPointer.assumingMemoryBound(to: Float32.self)
        pixels.withUnsafeBytes { raw in
            let pixels = raw.bindMemory(to: UInt8.self)
            for row in 0..<inputSize {
                let sourceY = min(height - 1, max(0, y + row - border))
                for column in 0..<inputSize {
                    let sourceX = min(width - 1, max(0, x + column - border))
                    let pixel = (sourceY * width + sourceX) * 4
                    let offset = row * strides[1] + column * strides[2]
                    for channel in 0..<3 {
                        tensor[channel * strides[0] + offset] = Float32(pixels[pixel + channel]) / 255
                    }
                }
            }
        }
    }

    private static func sampleReader(_ tensor: MLMultiArray) throws -> ([Int], (Int) -> Double) {
        guard tensor.shape.map(\.intValue).suffix(3).elementsEqual([3, core * 2, core * 2]) else { throw ComicError.modelUnavailable }
        let strides = Array(tensor.strides.map(\.intValue).suffix(3))
        switch tensor.dataType {
        case .double:
            let pointer = tensor.dataPointer.assumingMemoryBound(to: Double.self)
            return (strides, { [tensor] index in withExtendedLifetime(tensor) { pointer[index] } })
        case .float32:
            let pointer = tensor.dataPointer.assumingMemoryBound(to: Float32.self)
            return (strides, { [tensor] index in withExtendedLifetime(tensor) { Double(pointer[index]) } })
        default: return (strides, { tensor[$0].doubleValue })
        }
    }

    private static func fillSecond(_ input: MLMultiArray, first: MLMultiArray,
                                   width: Int, height: Int, x: Int, y: Int) throws {
        let (strides, sample) = try sampleReader(first)
        let targetStrides = input.strides.map(\.intValue)
        let target = input.dataPointer.assumingMemoryBound(to: Float32.self)
        for row in 0..<(core + 2 * border) {
            let globalY = min(height * 2 - 1, max(0, y * 2 + row - border))
            let sy = globalY - (y - 4) * 2
            for column in 0..<(core + 2 * border) {
                let globalX = min(width * 2 - 1, max(0, x * 2 + column - border))
                let sx = globalX - (x - 4) * 2
                for channel in 0..<3 {
                    let value = sample(channel * strides[0] + sy * strides[1] + sx * strides[2])
                    let clamped = min(1, max(0, value.isFinite ? value : 0))
                    target[channel * targetStrides[0] + row * targetStrides[1] + column * targetStrides[2]] = Float32((clamped * 255).rounded() / 255)
                }
            }
        }
    }

    private static func write(_ tensor: MLMultiArray, to output: UnsafeMutablePointer<UInt8>,
                              width: Int, height: Int, x: Int, y: Int, factor: Int, tile: Int) throws {
        let (strides, sample) = try sampleReader(tensor)
        for row in 0..<(min(tile, height - y) * factor) {
            for column in 0..<(min(tile, width - x) * factor) {
                let pixel = ((y * factor + row) * width * factor + x * factor + column) * 4
                let offset = row * strides[1] + column * strides[2]
                for channel in 0..<3 {
                    let value = sample(channel * strides[0] + offset)
                    output[pixel + channel] = UInt8((min(1, max(0, value.isFinite ? value : 0)) * 255).rounded())
                }
                output[pixel + 3] = 255
            }
        }
    }

    private static func trimCache(directory: URL, preserving destination: URL) {
        let files = FileManager.default
        let directories = ["2x", "4x"].contains(directory.lastPathComponent)
            ? ["2x", "4x"].map { directory.deletingLastPathComponent().appending(path: $0) } : [directory]
        var candidates: [(URL, Int, Date)] = []
        var total = 0
        for directory in directories {
            guard let iterator = files.enumerator(at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { continue }
            while let url = iterator.nextObject() as? URL {
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
                let size = values.fileSize ?? 0
                total += size
                if url != destination { candidates.append((url, size, values.contentModificationDate ?? .distantPast)) }
            }
        }
        for item in candidates.sorted(by: { $0.2 < $1.2 }) where total > 768 * 1024 * 1024 {
            if (try? files.removeItem(at: item.0)) != nil { total -= item.1 }
        }
    }
}
