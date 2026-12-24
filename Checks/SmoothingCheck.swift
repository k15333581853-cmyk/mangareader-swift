import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit

@main enum SmoothingCheck {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if CommandLine.arguments.count > 2 {
            let fixture = URL(fileURLWithPath: CommandLine.arguments[2])
            guard let source = CGImageSourceCreateWithURL(fixture as CFURL, nil),
                  let original = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  original.width == 800, original.height == 1270 else { throw ComicError.invalidImage }
            try save(original, to: folder.appending(path: "page29-original.png"))
            let before = try pixels(original)
            for level in SmoothingLevel.allCases where level != .off {
                let result = try PageSmoothing.render(original, level: level)
                try save(result, to: folder.appending(path: "page29-" + level.rawValue + ".png"))
                print("REAL PAGE: \(level.rawValue), flat blue high-frequency RMS \(energy(before, width: 800)) -> \(energy(try pixels(result), width: 800))")
            }
        }
        let width = 128, height = 128
        var data = Data(count: width * height * 4)
        var seed: UInt64 = 719
        for y in 0..<height {
            for x in 0..<width {
                seed = seed &* 6364136223846793005 &+ 1
                let value: UInt8 = x == 64 ? 0 : UInt8(190 + Int((seed >> 32) % 15) - 7)
                let offset = (y * width + x) * 4
                for c in 0..<3 { data[offset + c] = value };data[offset + 3] = 255
            }
        }
        let input = try image(data, width: width, height: height)
        let off = try PageSmoothing.render(input, level: .off)
        guard off === input else { throw ComicError.invalidImage }
        let baseline = try pixels(input)
        let originalNoise = deviation(baseline, width: width, rect: (5, 5, 50, 110))
        for level in SmoothingLevel.allCases where level != .off {
            let output = try PageSmoothing.render(input, level: level)
            guard output.width == width, output.height == height else { throw ComicError.invalidImage }
            let actual = try pixels(output)
            let noise = deviation(actual, width: width, rect: (5, 5, 50, 110))
            guard noise < originalNoise * 0.9, actual[(50 * width + 64) * 4] < 25,
                  actual[(50 * width + 70) * 4] > 165 else {
                throw ComicError.remote("Noise/line preservation failed for \(level): \(originalNoise) -> \(noise)")
            }
            print("PASS: \(level.rawValue) noise deviation \(originalNoise) -> \(noise), one-pixel black line preserved")
        }
        var textBytes = Data(repeating: 255, count: 128 * 64 * 4)
        for y in 8..<56 { for x in 40...43 {
            let value: UInt8 = (x == 40 || x == 43) ? 96 : 0
            for c in 0..<3 { textBytes[(y * 128 + x) * 4 + c] = value }
        }}
        let textImage = try image(textBytes, width: 128, height: 64)
        let originalText = try pixels(textImage)
        let smoothedText = try pixels(PageSmoothing.render(textImage, level: .strong, protectText: true))
        var error = 0.0, count = 0.0
        for y in 10..<54 { for x in 38...45 { for c in 0..<3 {
            let offset = (y * 128 + x) * 4 + c
            error += Double(abs(Int(originalText[offset]) - Int(smoothedText[offset])));count += 1
        }}}
        guard error / count < 1 else { throw ComicError.remote("Protected text edge mismatch: \(error / count)") }
        try save(textImage, to: folder.appending(path: "text-original.png"))
        try save(PageSmoothing.render(textImage, level: .strong, protectText: true), to: folder.appending(path: "text-protected.png"))
        print("PASS: light-balloon antialiased character edges preserved at native size, MAE=\(error / count)")
        let chinese = try chineseText()
        let protectedChinese = try PageSmoothing.render(chinese, level: .strong, protectText: true)
        let rawChinese = try pixels(chinese), protectedPixels = try pixels(protectedChinese)
        var textError = 0.0, textSamples = 0
        for offset in stride(from: 0, to: rawChinese.count, by: 4) where rawChinese[offset] < 240 {
            textError += Double(abs(Int(rawChinese[offset]) - Int(protectedPixels[offset]))); textSamples += 1
        }
        guard textSamples > 100, textError / Double(textSamples) < 3 else {
            throw ComicError.remote("Chinese dialogue strokes changed: \(textError / Double(max(1, textSamples)))")
        }
        try save(chinese, to: folder.appending(path: "dialogue-original.png"))
        try save(protectedChinese, to: folder.appending(path: "dialogue-protected.png"))
        try save(PageSmoothing.render(chinese, level: .strong, protectText: false), to: folder.appending(path: "dialogue-unprotected.png"))
        print("PASS: actual small Chinese dialogue lettering preserved, stroke MAE=\(textError / Double(textSamples))")
        let pdfURL = folder.appending(path: "scan.pdf")
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        let context = CGContext(pdfURL as CFURL, mediaBox: &box, nil)!
        context.beginPDFPage(nil);context.draw(input, in: box);context.endPDFPage();context.closePDF()
        let first = CGPDFDocument(CGDataProvider(url: pdfURL as CFURL)!)!
        guard PDFImageSampling.nativeEdge(first.page(at: 1)!) == width else { throw ComicError.invalidImage }
        let nestedURL = folder.appending(path: "nested.pdf")
        let nestedContext = CGContext(nestedURL as CFURL, mediaBox: &box, nil)!
        nestedContext.beginPDFPage(nil);nestedContext.drawPDFPage(first.page(at: 1)!);nestedContext.endPDFPage();nestedContext.closePDF()
        let nested = CGPDFDocument(CGDataProvider(url: nestedURL as CFURL)!)!
        guard PDFImageSampling.nativeEdge(nested.page(at: 1)!) == width else { throw ComicError.invalidImage }
        print("PASS: direct and nested PDF image resources preserve their native sampling resolution")

    }
    static func chineseText() throws -> CGImage {
        guard let context = CGContext(data: nil, width: 360, height: 96, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ComicError.invalidImage }
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 360, height: 96))
        for (size, y) in [(CGFloat(16), CGFloat(60)), (CGFloat(22), CGFloat(20))] {
            let text = NSAttributedString(string: "你看，我给你也挖了个坑……", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("PingFangSC-Regular" as CFString, size, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
            ])
            context.textPosition = CGPoint(x: 8, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        guard let image = context.makeImage() else { throw ComicError.invalidImage }; return image
    }
    static func image(_ data: Data, width: Int, height: Int) throws -> CGImage {
        guard let provider = CGDataProvider(data: data as CFData), let result = CGImage(width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue).union(.byteOrder32Big),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw ComicError.invalidImage }
        return result
    }
    static func pixels(_ image: CGImage) throws -> Data {
        var bytes = Data(count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ComicError.invalidImage }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }; return bytes
    }
    static func deviation(_ data: Data, width: Int, rect: (Int, Int, Int, Int)) -> Double {
        var sum = 0.0, squares = 0.0, count = 0.0
        for y in rect.1..<(rect.1 + rect.3) { for x in rect.0..<(rect.0 + rect.2) {
            let v = Double(data[(y * width + x) * 4]);sum += v;squares += v * v;count += 1
        }}
        return sqrt(max(0, squares / count - pow(sum / count, 2)))
    }
    static func energy(_ data: Data, width: Int) -> Double {
        var sum = 0.0, count = 0.0
        for y in 221..<279 { for x in 49..<77 {
            let p = (y * width + x) * 4
            let value = 4 * Double(data[p]) - Double(data[p - 4]) - Double(data[p + 4]) - Double(data[p - width * 4]) - Double(data[p + width * 4])
            sum += value * value;count += 1
        }};return sqrt(sum / count)
    }
    static func save(_ image: CGImage, to url: URL) throws {
        guard let encoder = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { throw ComicError.invalidImage }
        CGImageDestinationAddImage(encoder, image, nil)
        guard CGImageDestinationFinalize(encoder) else { throw ComicError.invalidImage }
    }
}
