import CoreGraphics
import CoreImage
import Foundation

enum SmoothingLevel: String, CaseIterable, Sendable {
    case off, gentle, standard, strong
    var label: String {
        switch self { case .off: "关闭"; case .gentle: "轻柔"; case .standard: "标准"; case .strong: "较强" }
    }
    var noiseLevel: Double {
        switch self { case .off: 0; case .gentle: 0.05; case .standard: 0.08; case .strong: 0.12 }
    }
}

/// Contexts can be reused across render queues; each operation owns its filter.
/// Filtering is done before display scaling or optional super-resolution.
enum PageSmoothing {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    static func render(_ source: CGImage, level: SmoothingLevel, protectText: Bool = true) throws -> CGImage {
        guard level != .off else { return source }
        // Keep exceptional pages readable without allocating another huge bitmap.
        guard source.width <= 6000, source.height <= 6000,
              source.width * source.height <= 24_000_000 else { return source }
        try Task.checkCancellation()
        guard let filter = CIFilter(name: "CINoiseReduction") else { throw ComicError.invalidImage }
        let input = CIImage(cgImage: source)
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(level.noiseLevel, forKey: "inputNoiseLevel")
        filter.setValue(0.0, forKey: "inputSharpness")
        guard let filtered = filter.outputImage else { throw ComicError.invalidImage }
        let output = protectText ? textComposite(original: input, processed: filtered, scale: 1) : filtered
        guard let image = context.createCGImage(output, from: input.extent, format: .RGBA8,
                                               colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else {
            throw ComicError.invalidImage
        }
        try Task.checkCancellation()
        return image
    }
    /// Protect light speech balloons and their thin dark letter edges. The
    /// mask is derived before denoising, so smoothing cannot erase a stroke.
    private static func textComposite(original: CIImage, processed: CIImage, scale: CGFloat) -> CIImage {
        let minimum = original.applyingFilter("CIMinimumComponent")
        let white = minimum.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 10, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 10, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 10, w: 0),
            "inputBiasVector": CIVector(x: -7.5, y: -7.5, z: -7.5, w: 0)
        ]).applyingFilter("CIColorClamp")
        let mask = white.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": 2])
            .cropped(to: original.extent).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let originalScaled = original.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": scale, "inputAspectRatio": 1])
        return originalScaled.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: processed, kCIInputMaskImageKey: mask])
            .cropped(to: processed.extent)
    }

    static func restoreText(original: CGImage, processed: CGImage) throws -> CGImage {
        try Task.checkCancellation()
        let scale = CGFloat(processed.width) / CGFloat(original.width)
        let result = textComposite(original: CIImage(cgImage: original), processed: CIImage(cgImage: processed), scale: scale)
        guard let image = context.createCGImage(result, from: result.extent, format: .RGBA8,
                                               colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { throw ComicError.invalidImage }
        try Task.checkCancellation()
        return image
    }

}

/// A single scanned bitmap should be filtered at its embedded resolution,
/// rather than first magnifying its JPEG grain to a 6000-pixel PDF thumbnail.
/// Mixed/vector pages keep the caller's normal rendering resolution.
enum PDFImageSampling {
    private final class State { var images = 0; var edge = 0; var visits = 0; var truncated = false; var hasFonts = false }
    private final class Probe {
        let state: State
        let depth: Int
        init(_ state: State, depth: Int) { self.state = state; self.depth = depth }
        func inspect(_ object: CGPDFObjectRef) {
            state.visits += 1
            guard state.visits <= 128, depth < 6 else { state.truncated = true; return }
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                  let dictionary = CGPDFStreamGetDictionary(stream) else { return }
            var subtype: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(dictionary, "Subtype", &subtype), let subtype else { return }
            switch String(cString: subtype) {
            case "Image":
                var width: CGPDFInteger = 0, height: CGPDFInteger = 0
                guard CGPDFDictionaryGetInteger(dictionary, "Width", &width), CGPDFDictionaryGetInteger(dictionary, "Height", &height), width > 0, height > 0 else { state.truncated = true; return }
                state.images += 1
                state.edge = max(state.edge, max(width, height))
            case "Form": PDFImageSampling.scan(dictionary, state: state, depth: depth + 1)
            default: break
            }
        }
    }
    private static func scan(_ dictionary: CGPDFDictionaryRef, state: State, depth: Int) {
        var resources: CGPDFDictionaryRef?, objects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources else { return }
        var fonts: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(resources, "Font", &fonts), let fonts, CGPDFDictionaryGetCount(fonts) > 0 { state.hasFonts = true }
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return }
        let probe = Probe(state, depth: depth)
        CGPDFDictionaryApplyFunction(objects, { _, object, context in
            guard let context else { return }
            Unmanaged<Probe>.fromOpaque(context).takeUnretainedValue().inspect(object)
        }, Unmanaged.passUnretained(probe).toOpaque())
    }
    static func nativeEdge(_ page: CGPDFPage) -> Int? {
        guard let dictionary = page.dictionary else { return nil }
        let state = State()
        scan(dictionary, state: state, depth: 0)
        return state.images == 1 && !state.truncated && !state.hasFonts && state.edge > 0 ? state.edge : nil
    }
}
