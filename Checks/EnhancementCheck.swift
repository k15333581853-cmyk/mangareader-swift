import CoreGraphics
import Foundation
import ImageIO

@main
enum EnhancementCheck {
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else { throw ComicError.modelUnavailable }
        let weights = URL(fileURLWithPath: CommandLine.arguments[1])
        let output = URL(fileURLWithPath: CommandLine.arguments[2])
        let width = 173
        let height = 157
        let image = try sample(width: width, height: height)
        try await Enhancement(modelURL: weights).render(source: image, to: output)
        guard let source = CGImageSourceCreateWithURL(output as CFURL, nil),
              let result = CGImageSourceCreateImageAtIndex(source, 0, nil),
              result.width == width * 2, result.height == height * 2 else {
            throw ComicError.invalidImage
        }
        let pixels = try raster(result)
        for x in [278, 284, 290] {
            guard pixels[(80 * result.width + x) * 4] < 110 else { throw ComicError.invalidImage }
        }
        guard pixels[(80 * result.width + 50) * 4] > 175 else { throw ComicError.invalidImage }
        print("PASS: actual Core ML inference, odd-size input, 2× output and continuity across a tile boundary")
        let engine = Enhancement(modelURL: weights)
        let referenceURL = output.deletingLastPathComponent().appending(path: "reference4.png")
        let fourURL = output.deletingLastPathComponent().appending(path: "tiled4.png")
        try await engine.render(source: result, to: referenceURL)
        try await engine.render(source: image, to: fourURL, scale: .four)
        guard let a = CGImageSourceCreateWithURL(referenceURL as CFURL, nil),
              let b = CGImageSourceCreateWithURL(fourURL as CFURL, nil),
              let reference = CGImageSourceCreateImageAtIndex(a, 0, nil),
              let four = CGImageSourceCreateImageAtIndex(b, 0, nil),
              four.width == width * 4, four.height == height * 4 else { throw ComicError.invalidImage }
        let expected = try raster(reference), actual = try raster(four)
        var difference = 0.0, boundary = 0.0, boundarySamples = 0
        for y in 0..<four.height {
            for x in 0..<four.width {
                for c in 0..<3 {
                    let offset = (y * four.width + x) * 4 + c
                    let delta = Double(abs(Int(expected[offset]) - Int(actual[offset])))
                    difference += delta
                    if x < 4 || y < 4 || x > four.width - 5 || y > four.height - 5 || x % 284 < 4 || y % 284 < 4 {
                        boundary += delta; boundarySamples += 1
                    }
                }
            }
        }
        let mae = difference / Double(four.width * four.height * 3)
        let boundaryMAE = boundary / Double(boundarySamples)
        guard mae < 1, boundaryMAE < 1 else {
            throw ComicError.remote("4× tiled/reference mismatch: \(mae), boundary \(boundaryMAE)")
        }
        let tooLarge = try sample(width: 1500, height: 1400)
        do {
            try await engine.render(source: tooLarge, to: output.appendingPathExtension("oversize"), scale: .four)
            throw ComicError.invalidImage
        } catch ComicError.remote(let message) {
            guard message == EnhancementScale.four.limitDescription else { throw ComicError.invalidImage }
        }
        print("PASS: real 4× inference matches sequential 2× reference; MAE=\(mae), edges/seams=\(boundaryMAE); oversized input rejected")
        let lettering = try thinText()
        for factor in [EnhancementScale.two, .four] {
            let protectedURL = output.deletingLastPathComponent().appending(path: "text-\(factor.rawValue)x.png")
            try await engine.render(source: lettering, to: protectedURL, scale: factor, protectText: true)
            guard let source = CGImageSourceCreateWithURL(protectedURL as CFURL, nil),
                  let protected = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  protected.width == 96 * factor.rawValue, protected.height == 64 * factor.rawValue else { throw ComicError.invalidImage }
            let bytes = try raster(protected)
            let y = 32 * factor.rawValue
            let dark = bytes[(y * protected.width + 41 * factor.rawValue + factor.rawValue / 2) * 4]
            let light = bytes[(y * protected.width + 48 * factor.rawValue) * 4]
            guard dark < 30, light > 235 else { throw ComicError.remote("Thin text contrast lost at \(factor.rawValue)×: \(dark)/\(light)") }
        }
        print("PASS: protected antialiased thin lettering retains dark strokes and light balloon background in actual 2× and 4× model output")
        let managed = output.deletingLastPathComponent().appending(path: "managed-cache")
        try FileManager.default.createDirectory(at: managed.appending(path: "4x"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fourURL, to: managed.appending(path: "4x/test.png"))
        try await engine.clearCache(directory: managed)
        guard FileManager.default.fileExists(atPath: weights.path), FileManager.default.fileExists(atPath: output.path),
              try FileManager.default.contentsOfDirectory(atPath: managed.path).isEmpty else { throw ComicError.invalidImage }
        print("PASS: enhancement-cache cleanup preserves the bundled model and original image")
    }

    static func thinText() throws -> CGImage {
        var data = Data(repeating: 255, count: 96 * 64)
        for y in 8..<56 { for x in 40...43 { data[y * 96 + x] = (x == 40 || x == 43) ? 96 : 0 } }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: 96, height: 64, bitsPerComponent: 8, bitsPerPixel: 8,
                  bytesPerRow: 96, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
                  decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw ComicError.invalidImage }
        return image
    }

    static func sample(width: Int, height: Int) throws -> CGImage {
        var data = Data(repeating: 245, count: width * height)
        for y in 0..<height {
            for x in 134..<150 { data[y * width + x] = 16 }
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ComicError.invalidImage
        }
        return image
    }

    static func raster(_ image: CGImage) throws -> Data {
        var data = Data(count: image.width * image.height * 4)
        try data.withUnsafeMutableBytes { buffer in
            let bitmap = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: bitmap) else { throw ComicError.invalidImage }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return data
    }
}
