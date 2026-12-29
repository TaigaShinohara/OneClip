import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// sRGB（0...1）。範囲外や非有限値は丸めて、描画側へ不正な値を渡さない。
struct AnnotationRGB: Sendable, Equatable {
    let red: Double, green: Double, blue: Double
    init(red: Double, green: Double, blue: Double) {
        func clamp(_ v: Double) -> Double { v.isFinite ? min(1, max(0, v)) : 0 }
        self.red = clamp(red); self.green = clamp(green); self.blue = clamp(blue)
    }
    init(hex value: UInt32) {
        self.init(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
    /// "#RRGGBB"。それ以外は nil。
    init?(hexString: String) {
        guard hexString.count == 7, hexString.hasPrefix("#"), let v = UInt32(hexString.dropFirst(), radix: 16) else { return nil }
        self.init(hex: v)
    }
    var hexString: String {
        func byte(_ v: Double) -> Int { Int((v * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }
    /// WCAG の相対輝度。
    var luminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(red) + 0.7152 * lin(green) + 0.0722 * lin(blue)
    }
    var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
    static func contrast(_ a: Double, _ b: Double) -> Double { (max(a, b) + 0.05) / (min(a, b) + 0.05) }
}

/// 編集画面の色は「メイン・白・黒・カスタム」の4種。
/// メインは普段のスクショやUIでほぼ使われないマゼンタ（#E4007C）。赤や青の中にあっても見つけやすい。
enum AnnotationColor: Sendable, Equatable {
    case main, white, black
    case custom(AnnotationRGB)

    static let mainRGB = AnnotationRGB(hex: 0xE4007C)
    static let whiteRGB = AnnotationRGB(hex: 0xFAFAFA)
    static let blackRGB = AnnotationRGB(hex: 0x141414)
    /// カスタムの初期値（メインと区別できる色）。
    static let defaultCustomRGB = AnnotationRGB(hex: 0x00A6A6)
    static let presets: [AnnotationColor] = [.main, .white, .black]

    var isCustom: Bool { if case .custom = self { return true } else { return false } }

    var displayName: String {
        switch self {
        case .main: return "メインカラー"
        case .white: return "白"
        case .black: return "黒"
        case .custom: return "カスタム"
        }
    }

    var rgb: AnnotationRGB {
        switch self {
        case .main: return Self.mainRGB
        case .white: return Self.whiteRGB
        case .black: return Self.blackRGB
        case .custom(let value): return value
        }
    }

    var cgColor: CGColor { rgb.cgColor }

    private static let dark = CGColor(gray: 0.08, alpha: 1)
    private static let light = CGColor(gray: 1, alpha: 1)

    /// 色の上や縁取りに使う、コントラスト比が高い方（白または黒）。
    var contrastColor: CGColor {
        let l = rgb.luminance
        return AnnotationRGB.contrast(l, 1) >= AnnotationRGB.contrast(l, 0.0075) ? Self.light : Self.dark
    }
    var textOnColor: CGColor { contrastColor }

    /// 保存形式: "main" / "white" / "black" / "#RRGGBB"。旧版の色名（red など）や不正値は nil。
    var storedValue: String {
        switch self {
        case .main: return "main"
        case .white: return "white"
        case .black: return "black"
        case .custom(let value): return value.hexString
        }
    }
    init?(storedValue: String?) {
        switch storedValue {
        case "main": self = .main
        case "white": self = .white
        case "black": self = .black
        case let v? where v.hasPrefix("#"):
            guard let rgb = AnnotationRGB(hexString: v) else { return nil }
            self = .custom(rgb)
        default: return nil
        }
    }
}

/// Points use the original image's top-left origin, normalized to 0...1.
struct CaptureAnnotation: Sendable, Identifiable, Equatable {
    enum Kind: Sendable, Equatable { case comment, rectangle, freehand, number }
    let id: UUID
    var kind: Kind
    var start: CGPoint
    var end: CGPoint
    var text: String
    /// 新規配置時に切り抜きに合わせた折り返し幅。元画像の画素単位。
    var commentWidth: CGFloat?
    var number: Int
    var color: AnnotationColor
    var points: [CGPoint]
    init(id: UUID = UUID(), kind: Kind, start: CGPoint, end: CGPoint,
         text: String = "", number: Int = 1, color: AnnotationColor = .main,
         points: [CGPoint] = []) {
        self.id = id; self.kind = kind; self.start = start; self.end = end
        self.text = text; self.number = number; self.color = color
        self.points = points
    }
}

enum CaptureAnnotationError: Error, Equatable, LocalizedError, Sendable {
    case tooManyAnnotations, invalidAnnotation, textLimit, emptyComment, commentDoesNotFit
    case invalidImageSource, unsupportedImage
    var errorDescription: String? {
        switch self {
        case .tooManyAnnotations: "注釈は100個までです。"
        case .invalidAnnotation: "注釈の位置・大きさ・番号を確認してください。"
        case .textLimit: "コメントは500文字までにしてください。絵文字や結合文字は複数文字として数える場合があります。"
        case .emptyComment: "コメントを入力してください。"
        case .commentDoesNotFit: "コメントを画像内に収められません。短くするか、大きい画像を使ってください。"
        case .invalidImageSource: "保存したPNG画像を読み込めませんでした。"
        case .unsupportedImage: "この画像形式には対応していません。8ビットのPNGを使ってください。"
        }
    }
}

/// Rasterizes annotations into PNG pixels; no editable layer or original is embedded.
/// Estimates cover owned buffers, not framework-private allocations or total process RSS.
enum CaptureAnnotationRenderer {
    static let maximumAnnotations = 100
    static let maximumCommentCharacters = 500
    private static let maximumCommentUTF16 = 2_000

    /// 末尾を削るとき、絵文字や結合文字の途中で分割しない。
    static func excessCommentCharacters(_ text: String) -> Int {
        var units = 0
        var kept = 0
        for character in text.prefix(maximumCommentCharacters) {
            units += character.utf16.count
            if units > maximumCommentUTF16 { break }
            kept += 1
        }
        return text.count - kept
    }
        private static var white: CGColor { CGColor(gray: 1, alpha: 1) }
    private static var black: CGColor { CGColor(gray: 0.08, alpha: 1) }

    /// Metadata and file-size checks precede full decode. Normalize into an owned RGBA
    /// bitmap, so the returned image does not retain an ImageIO compressed-data provider.
    static func load(from url: URL, limits: M0ImageLimits = .init(),
                     retainingExtraBytes: Int = 0) throws -> M0ImageAsset {
        try Task.checkCancellation()
        try validateLimits(limits, extra: retainingExtraBytes)
        guard url.isFileURL else { throw CaptureAnnotationError.invalidImageSource }
        // Reserve the encoded Data and a possible ImageIO/CFData bridge before reading.
        guard retainingExtraBytes < limits.maximumImageBytes else { throw M0ImageError.memoryLimit }
        let maximumEncodedBytes = (limits.maximumImageBytes - retainingExtraBytes) / 2
        let archive = CaptureArchive(directory: url.standardizedFileURL.deletingLastPathComponent())
        let png = try archive.readSavedPNG(url, maximumBytes: maximumEncodedBytes)
        return try load(png: png, limits: limits, retainingExtraBytes: retainingExtraBytes)
    }

    static func load(png: Data, limits: M0ImageLimits = .init(), retainingExtraBytes: Int = 0) throws -> M0ImageAsset {
        try Task.checkCancellation()
        try validateLimits(limits, extra: retainingExtraBytes)
        guard !png.isEmpty else { throw CaptureAnnotationError.invalidImageSource }
        let encodedStores = try multiply(png.count, 2)
        let encodedExtra = try add(retainingExtraBytes, encodedStores)
        guard encodedExtra <= limits.maximumImageBytes else { throw M0ImageError.memoryLimit }
        return try autoreleasepool {
            guard let source = CGImageSourceCreateWithData(png as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier,
                  CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                throw CaptureAnnotationError.invalidImageSource
            }
            let width = try positiveInteger(properties[kCGImagePropertyPixelWidth])
            let height = try positiveInteger(properties[kCGImagePropertyPixelHeight])
            guard try positiveInteger(properties[kCGImagePropertyDepth]) == 8 else { throw CaptureAnnotationError.unsupportedImage }
            let rgbaStride = try multiply(width, 4)
            let decodeStride = try multiply(try add(rgbaStride, 255) / 256, 256)
            _ = try makePlan(width: width, height: height, sourceStride: decodeStride,
                             annotationReserve: 0, limits: limits, extra: encodedExtra)
            try Task.checkCancellation()
            guard let decoded = CGImageSourceCreateImageAtIndex(source, 0,
                    [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                  decoded.width == width, decoded.height == height,
                  decoded.bitsPerComponent == 8, decoded.bitsPerPixel <= 32,
                  !decoded.bitmapInfo.contains(.floatComponents) else { throw CaptureAnnotationError.unsupportedImage }
            _ = try makePlan(width: width, height: height, sourceStride: decoded.bytesPerRow,
                             annotationReserve: 0, limits: limits, extra: encodedExtra)
            try Task.checkCancellation()
            let normalized = try normalize(decoded, stride: rgbaStride)
            try Task.checkCancellation()
            return M0ImageAsset(image: normalized)
        }
    }

    static func makePlan(image: CGImage, annotations: [CaptureAnnotation], limits: M0ImageLimits = .init(),
                         retainingExtraBytes: Int = 0) throws -> M0CompositionPlan {
        try validateAnnotations(annotations)
        let longest = annotations.map { $0.text.utf16.count }.max() ?? 0
        // Only one CoreText layout is live at a time; text is bounded before layout.
        let reserve = annotations.isEmpty ? 0 : try add(1_048_576, multiply(longest, 1_024))
        let plan = try makePlan(width: image.width, height: image.height, sourceStride: image.bytesPerRow,
                                annotationReserve: reserve, limits: limits, extra: retainingExtraBytes)
        let size = CGSize(width: image.width, height: image.height)
        for annotation in annotations { _ = try bounds(for: annotation, imageSize: size) }
        return plan
    }

    static func render(image: CGImage, annotations: [CaptureAnnotation], cropRect: CGRect? = nil,
                       limits: M0ImageLimits = .init(), retainingExtraBytes: Int = 0,
                       checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() }) throws -> M0CompositionResult {
        try checkCancellation()
        let result = try autoreleasepool {
            let fullPlan = try makePlan(image: image, annotations: annotations, limits: limits, retainingExtraBytes: retainingExtraBytes)
            try checkCancellation()
            let rendered = try renderedImage(image: image, annotations: annotations, checkCancellation: checkCancellation)
            try checkCancellation()
            let output: CGImage
            let plan: M0CompositionPlan
            if let cropRect {
                let bounds = CGRect(x: 0, y: 0, width: rendered.width, height: rendered.height)
                let rect = cropRect.integral.intersection(bounds)
                guard rect.width >= 1, rect.height >= 1 else { throw CaptureAnnotationError.invalidAnnotation }
                let width = Int(rect.width), height = Int(rect.height)
                plan = try makePlan(width: width, height: height, sourceStride: rendered.bytesPerRow,
                                    annotationReserve: 0, limits: limits, extra: retainingExtraBytes)
                guard let context = makeContext(width: width, height: height, stride: try multiply(width, 4)),
                      let piece = rendered.cropping(to: rect) else { throw M0ImageError.contextCreationFailed }
                context.interpolationQuality = .none
                context.draw(piece, in: CGRect(x: 0, y: 0, width: width, height: height))
                guard let croppedImage = context.makeImage() else { throw M0ImageError.contextCreationFailed }
                output = croppedImage
            } else {
                output = rendered
                plan = fullPlan
            }
            let buffer = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(buffer as CFMutableData,
                    UTType.png.identifier as CFString, 1, nil) else { throw M0ImageError.encodingFailed }
            CGImageDestinationAddImage(destination, output, nil)
            guard CGImageDestinationFinalize(destination) else { throw M0ImageError.encodingFailed }
            try checkCancellation()
            // The plan's extras include the output bitmap. Check two PNG stores before bridging.
            let retained = try M0ImageComposer.validateEncodedBytes(plan: plan, pngByteCount: buffer.length,
                                                                    isSingleImage: true, limits: limits)
            let png = Data(referencing: buffer)
            return M0CompositionResult(image: output, pngData: png, plan: plan, actualImageBytes: retained)
        }
        try checkCancellation()
        return result
    }

    /// 正規化した切り抜き範囲を、画像内の整数画素の範囲へ丸める。小さすぎる範囲は最小8pxへ広げる。
    static func pixelCropRect(_ crop: CGRect, width: Int, height: Int) -> CGRect {
        let w = CGFloat(width), h = CGFloat(height)
        let minimum: CGFloat = 8
        var x0 = (crop.minX * w).rounded(), x1 = (crop.maxX * w).rounded()
        var y0 = (crop.minY * h).rounded(), y1 = (crop.maxY * h).rounded()
        x0 = min(max(x0, 0), w); x1 = min(max(x1, 0), w)
        y0 = min(max(y0, 0), h); y1 = min(max(y1, 0), h)
        if x1 - x0 < minimum { x1 = min(w, x0 + minimum); x0 = max(0, x1 - minimum) }
        if y1 - y0 < minimum { y1 = min(h, y0 + minimum); y0 = max(0, y1 - minimum) }
        return CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
    }

    /// 注釈を焼き込んだ全体画像から、整数画素の範囲だけを新しいPNGへ切り出す。
    /// 注釈は元画像の座標で描いた後に切るため、残る注釈の位置は変わらない。
    static func cropped(_ result: M0CompositionResult, to rect: CGRect, limits: M0ImageLimits = .init(),
                        retainingExtraBytes: Int = 0) throws -> M0CompositionResult {
        let source = result.image
        let bounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let rect = rect.integral.intersection(bounds)
        guard rect.width >= 1, rect.height >= 1 else { throw CaptureAnnotationError.invalidAnnotation }
        let width = Int(rect.width), height = Int(rect.height)
        let plan = try makePlan(width: width, height: height, sourceStride: source.bytesPerRow,
                                annotationReserve: 0, limits: limits, extra: retainingExtraBytes)
        return try autoreleasepool {
            guard let context = makeContext(width: width, height: height, stride: try multiply(width, 4)) else {
                throw M0ImageError.contextCreationFailed
            }
            context.interpolationQuality = .none
            // CGImage.cropping は左上原点の画素座標。元画像を共有せず、新しい所有バッファへ描き直す。
            guard let piece = source.cropping(to: rect) else { throw M0ImageError.contextCreationFailed }
            context.draw(piece, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let output = context.makeImage() else { throw M0ImageError.contextCreationFailed }
            let buffer = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(buffer as CFMutableData,
                    UTType.png.identifier as CFString, 1, nil) else { throw M0ImageError.encodingFailed }
            CGImageDestinationAddImage(destination, output, nil)
            guard CGImageDestinationFinalize(destination) else { throw M0ImageError.encodingFailed }
            let retained = try M0ImageComposer.validateEncodedBytes(plan: plan, pngByteCount: buffer.length,
                                                                    isSingleImage: true, limits: limits)
            return M0CompositionResult(image: output, pngData: Data(referencing: buffer), plan: plan,
                                       actualImageBytes: retained)
        }
    }

    /// Shared by hit testing, selection frames and final output. Includes visible outlines.
    static func bounds(for annotation: CaptureAnnotation, imageSize: CGSize) throws -> CGRect {
        try validateAnnotation(annotation); try validateSize(imageSize)
        switch annotation.kind {
        case .comment:
            let layout = try commentLayout(annotation, size: imageSize)
            return layout.rect.union(CGRect(origin: layout.tailTip, size: .zero))
                .insetBy(dx: -4, dy: -4)
                .intersection(CGRect(origin: .zero, size: imageSize))
        case .number: return try numberLayout(annotation, size: imageSize).rect
        case .rectangle:
            return try rectangle(annotation, size: imageSize)
                .insetBy(dx: -outlineWidth(imageSize) / 2, dy: -outlineWidth(imageSize) / 2)
                .intersection(CGRect(origin: .zero, size: imageSize))
        case .freehand:
            guard !annotation.points.isEmpty else { throw CaptureAnnotationError.invalidAnnotation }
            let pixelPoints = annotation.points.map { point($0, size: imageSize, inset: 0) }
            let minX = pixelPoints.map(\.x).min()!, maxX = pixelPoints.map(\.x).max()!
            let minY = pixelPoints.map(\.y).min()!, maxY = pixelPoints.map(\.y).max()!
            let stroke = outlineWidth(imageSize)
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                .insetBy(dx: -stroke, dy: -stroke)
                .intersection(CGRect(origin: .zero, size: imageSize))
        }
    }

    /// The caller supplies a top-left-origin, Y-down pixel coordinate system.
    /// `backdrop` is the original image, blurred behind comment bubbles (frosted glass).
    /// Pass `blurredBackdrop` (from `makeBlurredBackdrop(for:)`) to reuse one blurred image across redraws.
    static func draw(_ annotations: [CaptureAnnotation], in context: CGContext, imageSize: CGSize,
                     backdrop: CGImage? = nil, blurredBackdrop: CGImage? = nil) throws {
        try validateAnnotations(annotations); try validateSize(imageSize)
        context.saveGState(); defer { context.restoreGState() }
        context.clip(to: CGRect(origin: .zero, size: imageSize))
        context.setAllowsAntialiasing(true); context.setShouldAntialias(true)
        context.setLineCap(.round); context.setLineJoin(.round)
        for annotation in annotations {
            try drawValidatedAnnotation(annotation, in: context, imageSize: imageSize,
                                        backdrop: backdrop, blurredBackdrop: blurredBackdrop)
        }
    }

    private static func drawValidatedAnnotation(_ annotation: CaptureAnnotation, in context: CGContext,
                                                imageSize: CGSize, backdrop: CGImage?, blurredBackdrop: CGImage?) throws {
        try autoreleasepool {
            switch annotation.kind {
            case .comment:
                let layout = try commentLayout(annotation, size: imageSize)
                let bubble = createBubblePath(rect: layout.rect, tailTip: layout.visibleTip)
                drawFrostedGlass(bubble, backdrop: backdrop, blurredBackdrop: blurredBackdrop,
                                 imageSize: imageSize, context: context)
                context.setStrokeColor(annotation.color.contrastColor)
                context.setLineWidth(min(4, min(imageSize.width, imageSize.height) / 3))
                context.addPath(bubble); context.strokePath()
                context.setStrokeColor(annotation.color.cgColor)
                context.setLineWidth(max(1.5, min(2.5, min(imageSize.width, imageSize.height) / 4)))
                context.addPath(bubble); context.strokePath()
                drawTextFrame(layout.frame, rect: layout.textRect, context: context)
            case .number:
                let layout = try numberLayout(annotation, size: imageSize)
                context.setFillColor(annotation.color.cgColor); context.fillEllipse(in: layout.rect.insetBy(dx: 1, dy: 1))
                context.setStrokeColor(annotation.color.contrastColor); context.setLineWidth(2)
                context.strokeEllipse(in: layout.rect.insetBy(dx: 1, dy: 1))
                drawCenteredLine(layout.line, rect: layout.rect, context: context)
            case .rectangle:
                stroke(CGPath(rect: try rectangle(annotation, size: imageSize), transform: nil), color: annotation.color, context: context, size: imageSize)
            case .freehand:
                guard annotation.points.count >= 2 else { break }
                let path = CGMutablePath()
                let pixelPoints = annotation.points.map { point($0, size: imageSize, inset: 0) }
                path.move(to: pixelPoints[0])
                for p in pixelPoints.dropFirst() { path.addLine(to: p) }
                stroke(path, color: annotation.color, context: context, size: imageSize)
            }
        }
    }

    private static func makePlan(width: Int, height: Int, sourceStride: Int, annotationReserve: Int,
                                 limits: M0ImageLimits, extra: Int) throws -> M0CompositionPlan {
        try validateLimits(limits, extra: extra)
        guard width > 0, height > 0, sourceStride > 0, annotationReserve >= 0 else { throw M0ImageError.invalidMetrics }
        guard max(width, height) <= limits.maximumDimension else { throw M0ImageError.dimensionLimit }
        let pixels = try multiply(width, height)
        guard pixels <= limits.maximumSourcePixels else { throw M0ImageError.sourcePixelLimit }
        guard pixels <= limits.maximumOutputPixels else { throw M0ImageError.outputPixelLimit }
        let source = try multiply(sourceStride, height), output = try multiply(width, height, 4)
        let png = try add(output, output / 100, 65_536)
        let preview = try multiply(min(width, 1_024), min(height, 1_024), 4)
        let common = try add(source, preview, extra, annotationReserve)
        let peak = max(try add(common, multiply(output, 2)), try add(common, output, multiply(png, 2)))
        guard peak <= limits.maximumImageBytes else { throw M0ImageError.memoryLimit }
        return M0CompositionPlan(width: width, height: height,
            placements: [M0ImagePlacement(index: 0, x: 0, y: 0, width: width, height: height, numberTop: nil)],
            sourcePixels: pixels, sourceBytes: source, outputBytes: output, pngReserveBytes: png,
            previewReserveBytes: preview, retainingExtraBytes: try add(extra, output, annotationReserve), estimatedPeakBytes: peak)
    }

    private static func normalize(_ image: CGImage, stride: Int) throws -> CGImage {
        guard let context = makeContext(width: image.width, height: image.height, stride: stride) else { throw M0ImageError.contextCreationFailed }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let result = context.makeImage() else { throw M0ImageError.contextCreationFailed }
        return result
    }

    private static func renderedImage(image: CGImage, annotations: [CaptureAnnotation],
                                      checkCancellation: @Sendable () throws -> Void) throws -> CGImage {
        let imageSize = CGSize(width: image.width, height: image.height)
        try validateAnnotations(annotations); try validateSize(imageSize)
        guard let context = makeContext(width: image.width, height: image.height, stride: try multiply(image.width, 4)) else { throw M0ImageError.contextCreationFailed }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        if !annotations.isEmpty {
            let commentCount = annotations.reduce(0) { $0 + ($1.kind == .comment ? 1 : 0) }
            let blurredBackdrop = commentCount >= 2 ? makeBlurredBackdrop(for: image) : nil
            context.saveGState()
            context.translateBy(x: 0, y: CGFloat(image.height)); context.scaleBy(x: 1, y: -1)
            context.clip(to: CGRect(origin: .zero, size: imageSize))
            context.setAllowsAntialiasing(true); context.setShouldAntialias(true)
            context.setLineCap(.round); context.setLineJoin(.round)
            for annotation in annotations {
                try checkCancellation()
                try drawValidatedAnnotation(annotation, in: context, imageSize: imageSize,
                                            backdrop: image, blurredBackdrop: blurredBackdrop)
            }
            context.restoreGState()
        }
        try checkCancellation()
        guard let output = context.makeImage() else { throw M0ImageError.contextCreationFailed }
        return output
    }

    private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private static let frostedWhite = CGColor(gray: 1, alpha: 0.62)

    private static func makeContext(width: Int, height: Int, stride: Int) -> CGContext? {
        guard let color = srgbColorSpace else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: stride, space: color,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    }

    private static let blurContext = CIContext(options: [.cacheIntermediates: false])

    /// 画像全体を1/4縮小して一度だけぼかす。対話的な再描画や複数吹き出し書き出しで毎回ぼかし直さないために使う。
    static func makeBlurredBackdrop(for image: CGImage) -> CGImage? {
        let scale: CGFloat = 0.25
        let width = max(1, Int(CGFloat(image.width) * scale)), height = max(1, Int(CGFloat(image.height) * scale))
        guard let small = makeContext(width: width, height: height, stride: width * 4) else { return nil }
        small.interpolationQuality = .medium
        small.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let reduced = small.makeImage() else { return nil }
        let input = CIImage(cgImage: reduced)
        let output = input.clampedToExtent().applyingGaussianBlur(sigma: 3).cropped(to: input.extent)
        return blurContext.createCGImage(output, from: input.extent)
    }

    /// 吹き出しの内側を、背後の原画像のぼかしと半透明の白で塗る。白の濃さは黒文字が読める下限を保つ。
    private static func drawFrostedGlass(_ bubble: CGPath, backdrop: CGImage?, blurredBackdrop: CGImage?,
                                         imageSize: CGSize, context: CGContext) {
        context.saveGState(); defer { context.restoreGState() }
        context.addPath(bubble); context.clip()
        if let blurredBackdrop {
            context.saveGState()
            context.translateBy(x: 0, y: imageSize.height); context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .high
            context.draw(blurredBackdrop, in: CGRect(origin: .zero, size: imageSize))
            context.restoreGState()
            context.setFillColor(frostedWhite); context.fill(bubble.boundingBoxOfPath)
            return
        }
        let area = bubble.boundingBoxOfPath.insetBy(dx: -24, dy: -24).integral
            .intersection(CGRect(origin: .zero, size: imageSize))
        if let backdrop, let blurred = blurredCrop(of: backdrop, area: area) {
            context.saveGState()
            context.translateBy(x: area.minX, y: area.maxY); context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .high
            context.draw(blurred, in: CGRect(origin: .zero, size: area.size))
            context.restoreGState()
        }
        context.setFillColor(frostedWhite); context.fill(area)
    }

    /// 縮小してからぼかすので、大きい吹き出しでも追加の画像メモリは元の範囲の1/16程度。
    private static func blurredCrop(of image: CGImage, area: CGRect) -> CGImage? {
        let scale: CGFloat = 0.25
        let width = max(1, Int(area.width * scale)), height = max(1, Int(area.height * scale))
        guard let crop = image.cropping(to: area),
              let small = makeContext(width: width, height: height, stride: width * 4) else { return nil }
        small.interpolationQuality = .medium
        small.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let reduced = small.makeImage() else { return nil }
        let input = CIImage(cgImage: reduced)
        let output = input.clampedToExtent().applyingGaussianBlur(sigma: 3).cropped(to: input.extent)
        return blurContext.createCGImage(output, from: input.extent)
    }

    /// 吹き出し本体の左上（画像ピクセル座標）。自動配置中の本体位置を確定するために使う。
    static func commentBodyOrigin(_ annotation: CaptureAnnotation, imageSize: CGSize) throws -> CGPoint {
        try validateAnnotation(annotation); try validateSize(imageSize)
        return try commentLayout(annotation, size: imageSize).rect.origin
    }

    /// 新規の吹き出しだけを切り抜き内へ寄せる。先端と元画像の座標系は保つ。
    static func fitNewComment(_ note: CaptureAnnotation, imageSize: CGSize, cropPixels: CGRect) throws -> CaptureAnnotation {
        try validateAnnotation(note)
        var layout = try commentLayout(note, size: imageSize)
        let area = cropPixels.insetBy(dx: 4, dy: 4)
        var result = note
        if layout.rect.width > area.width {
            result.commentWidth = area.width
            guard let wrapped = try? commentLayout(result, size: imageSize) else { return note }
            layout = wrapped
        }
        let body = layout.rect
        guard area.width >= body.width, area.height >= body.height else { return note }
        if area.contains(body) { return result }
        let x = clamp(body.minX, area.minX, area.maxX - body.width)
        var y = clamp(body.minY, area.minY, area.maxY - body.height)
        // 上側に入らない場合は、先端を本体で隠す前に下側を試す。
        if y + body.height > layout.tailTip.y - 4 && layout.tailTip.y + 24 + body.height <= area.maxY {
            y = layout.tailTip.y + 24
        }
        result.end = CGPoint(x: x / imageSize.width, y: y / imageSize.height)
        return result
    }

    /// 描画と同じ吹き出し形状（本体と尻尾）への当たり判定。
    static func commentContains(_ annotation: CaptureAnnotation, pixel: CGPoint, imageSize: CGSize,
                                tolerance: CGFloat) throws -> Bool {
        try validateAnnotation(annotation); try validateSize(imageSize)
        let layout = try commentLayout(annotation, size: imageSize)
        let path = createBubblePath(rect: layout.rect, tailTip: layout.visibleTip)
        return path.contains(pixel) || path.copy(strokingWithWidth: tolerance * 2, lineCap: .round,
                                                 lineJoin: .round, miterLimit: 10).contains(pixel)
    }

    // 指定座標は保持し、線だけを少し手前で止めて対象の文字を覆いにくくする。
    static func visibleCommentTip(rect: CGRect, target: CGPoint, clearance: CGFloat = 20) -> CGPoint {
        let dx = clamp(target.x, rect.minX, rect.maxX) - target.x
        let dy = clamp(target.y, rect.minY, rect.maxY) - target.y
        let distance = hypot(dx, dy)
        guard distance > 8 else { return target }
        let fraction = min(0.5, clearance / distance)
        return CGPoint(x: target.x + dx * fraction, y: target.y + dy * fraction)
    }

    static func commentSelection(_ note: CaptureAnnotation, imageSize: CGSize) throws -> (body: CGRect, handle: CGPoint) {
        try validateAnnotation(note); try validateSize(imageSize)
        let layout = try commentLayout(note, size: imageSize)
        // 縮小表示でも丸印が対象の文字にかからないよう、線の内側に置く。
        let handle = visibleCommentTip(rect: layout.rect, target: layout.visibleTip, clearance: 10)
        return (layout.rect, handle)
    }

    private struct CommentLayout {
        let rect: CGRect
        let textRect: CGRect
        let tailTip: CGPoint
        let frame: CTFrame
        var visibleTip: CGPoint { CaptureAnnotationRenderer.visibleCommentTip(rect: rect, target: tailTip) }
    }
    private static func commentLayout(_ annotation: CaptureAnnotation, size: CGSize) throws -> CommentLayout {
        let text = annotation.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw CaptureAnnotationError.emptyComment }
        let margin = min(5, min(size.width, size.height) / 8), padding: CGFloat = 9
        let fontSize = max(14, min(34, size.width / 40))
        let font = CTFontCreateWithName("HiraginoSans-W4" as CFString, fontSize, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): black
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let maxWidth = min(annotation.commentWidth ?? size.width, size.width - margin * 2)
        let maxHeight = size.height - margin * 2
        guard maxWidth > padding * 2, maxHeight > padding * 2 + fontSize else { throw CaptureAnnotationError.commentDoesNotFit }

        let tailTip = point(annotation.start, size: size, inset: margin)
        var bodyAnchor = point(annotation.end, size: size, inset: margin)

        for fraction in [CGFloat(0.42), 0.6, 0.8, 1] {
            let widthLimit = min(maxWidth, max(140, size.width * fraction))
            let suggested = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: 0),
                nil, CGSize(width: widthLimit - padding * 2, height: 1_000_000), nil)
            guard suggested.height.isFinite, suggested.height >= 0 else { throw CaptureAnnotationError.commentDoesNotFit }
            let innerHeight = ceil(suggested.height) + 2, height = innerHeight + padding * 2
            guard height <= maxHeight else { continue }
            // 短文は本文の幅まで縮める。下限は尻尾を付けられる大きさ。
            let width = min(widthLimit, max(fontSize * 2, ceil(suggested.width) + 2) + padding * 2)

            if abs(annotation.start.x - annotation.end.x) < 0.001 && abs(annotation.start.y - annotation.end.y) < 0.001 {
                let preferredY = tailTip.y - height - 44
                if tailTip.y - height - 24 >= margin {
                    bodyAnchor.y = max(margin, preferredY)
                } else {
                    bodyAnchor.y = min(size.height - margin - height, tailTip.y + 44)
                }
                bodyAnchor.x = clamp(tailTip.x - width / 2, margin, size.width - margin - width)
            }

            let rect = CGRect(x: clamp(bodyAnchor.x, margin, size.width - margin - width),
                              y: clamp(bodyAnchor.y, margin, size.height - margin - height), width: width, height: height)
            let textRect = rect.insetBy(dx: padding, dy: padding)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0),
                CGPath(rect: CGRect(origin: .zero, size: textRect.size), transform: nil), nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            guard visible.location == 0, visible.length >= attributed.length else { continue }
            return CommentLayout(rect: rect, textRect: textRect, tailTip: tailTip, frame: frame)
        }
        throw CaptureAnnotationError.commentDoesNotFit
    }

    static func createBubblePath(rect: CGRect, tailTip: CGPoint, radius: CGFloat = 8) -> CGPath {
        let path = CGMutablePath()
        if rect.insetBy(dx: -4, dy: -4).contains(tailTip) {
            path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
            return path
        }

        enum Edge { case top, bottom, left, right }
        let edge: Edge
        let dxLeft = rect.minX - tailTip.x
        let dxRight = tailTip.x - rect.maxX
        let dyTop = rect.minY - tailTip.y
        let dyBottom = tailTip.y - rect.maxY

        let maxDist = max(dxLeft, dxRight, dyTop, dyBottom)
        if maxDist == dyBottom { edge = .bottom }
        else if maxDist == dyTop { edge = .top }
        else if maxDist == dxLeft { edge = .left }
        else { edge = .right }

        let tailBaseWidth: CGFloat = min(24, max(12, radius * 2))
        let halfBase = tailBaseWidth / 2

        path.move(to: CGPoint(x: rect.minX + radius, y: rect.minY))

        // 上辺
        if edge == .top {
            let cx = clamp(tailTip.x, rect.minX + radius + halfBase, rect.maxX - radius - halfBase)
            path.addLine(to: CGPoint(x: cx - halfBase, y: rect.minY))
            path.addLine(to: tailTip)
            path.addLine(to: CGPoint(x: cx + halfBase, y: rect.minY))
        }
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                    tangent2End: CGPoint(x: rect.maxX, y: rect.minY + radius), radius: radius)

        // 右辺
        if edge == .right {
            let cy = clamp(tailTip.y, rect.minY + radius + halfBase, rect.maxY - radius - halfBase)
            path.addLine(to: CGPoint(x: rect.maxX, y: cy - halfBase))
            path.addLine(to: tailTip)
            path.addLine(to: CGPoint(x: rect.maxX, y: cy + halfBase))
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                    tangent2End: CGPoint(x: rect.maxX - radius, y: rect.maxY), radius: radius)

        // 下辺
        if edge == .bottom {
            let cx = clamp(tailTip.x, rect.minX + radius + halfBase, rect.maxX - radius - halfBase)
            path.addLine(to: CGPoint(x: cx + halfBase, y: rect.maxY))
            path.addLine(to: tailTip)
            path.addLine(to: CGPoint(x: cx - halfBase, y: rect.maxY))
        }
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                    tangent2End: CGPoint(x: rect.minX, y: rect.maxY - radius), radius: radius)

        // 左辺
        if edge == .left {
            let cy = clamp(tailTip.y, rect.minY + radius + halfBase, rect.maxY - radius - halfBase)
            path.addLine(to: CGPoint(x: rect.minX, y: cy + halfBase))
            path.addLine(to: tailTip)
            path.addLine(to: CGPoint(x: rect.minX, y: cy - halfBase))
        }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                    tangent2End: CGPoint(x: rect.minX + radius, y: rect.minY), radius: radius)

        path.closeSubpath()
        return path
    }

    private struct NumberLayout { let rect: CGRect; let line: CTLine }
    private static func numberLayout(_ annotation: CaptureAnnotation, size: CGSize) throws -> NumberLayout {
        let fontSize = max(12, min(28, min(size.width, size.height) / 24))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(annotation.number), attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): annotation.color.textOnColor
        ]) as CFAttributedString)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)), radius = ceil(max(fontSize, width / 2 + 6))
        guard radius * 2 + 2 <= min(size.width, size.height) else { throw CaptureAnnotationError.invalidAnnotation }
        let center = point(annotation.start, size: size, inset: radius + 1)
        return NumberLayout(rect: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2), line: line)
    }

    private static func drawTextFrame(_ frame: CTFrame, rect: CGRect, context: CGContext) {
        context.saveGState(); context.translateBy(x: rect.minX, y: rect.maxY); context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity; CTFrameDraw(frame, context); context.restoreGState()
    }
    private static func drawCenteredLine(_ line: CTLine, rect: CGRect, context: CGContext) {
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        context.saveGState(); context.translateBy(x: rect.minX, y: rect.maxY); context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: (rect.width - width) / 2, y: (rect.height - ascent - descent) / 2 + descent)
        CTLineDraw(line, context); context.restoreGState()
    }

    private static func rectangle(_ annotation: CaptureAnnotation, size: CGSize) throws -> CGRect {
        let inset = outlineWidth(size) / 2
        let first = point(annotation.start, size: size, inset: inset), last = point(annotation.end, size: size, inset: inset)
        let rect = CGRect(x: min(first.x, last.x), y: min(first.y, last.y), width: abs(first.x - last.x), height: abs(first.y - last.y))
        guard rect.width >= 1, rect.height >= 1 else { throw CaptureAnnotationError.invalidAnnotation }
        return rect
    }
    private static func stroke(_ path: CGPath, color: AnnotationColor, context: CGContext, size: CGSize) {
        context.addPath(path); context.setStrokeColor(color.contrastColor); context.setLineWidth(outlineWidth(size)); context.strokePath()
        context.addPath(path); context.setStrokeColor(color.cgColor); context.setLineWidth(max(0.5, outlineWidth(size) - 2)); context.strokePath()
    }
    private static func outlineWidth(_ size: CGSize) -> CGFloat { min(min(size.width, size.height), max(3, min(6, min(size.width, size.height) / 80))) }
    private static func point(_ p: CGPoint, size: CGSize, inset: CGFloat) -> CGPoint {
        CGPoint(x: clamp(clamp(p.x, 0, 1) * size.width, inset, size.width - inset), y: clamp(clamp(p.y, 0, 1) * size.height, inset, size.height - inset))
    }
    private static func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat { max(lower, min(max(lower, upper), value)) }
    private static func validateAnnotations(_ annotations: [CaptureAnnotation]) throws {
        guard annotations.count <= maximumAnnotations else { throw CaptureAnnotationError.tooManyAnnotations }
        for annotation in annotations { try validateAnnotation(annotation) }
    }
    private static func validateAnnotation(_ a: CaptureAnnotation) throws {
        guard a.start.x.isFinite, a.start.y.isFinite, a.end.x.isFinite, a.end.y.isFinite else { throw CaptureAnnotationError.invalidAnnotation }
        guard a.text.count <= maximumCommentCharacters, a.text.utf16.count <= maximumCommentUTF16 else { throw CaptureAnnotationError.textLimit }
        if let width = a.commentWidth, !width.isFinite || width <= 0 { throw CaptureAnnotationError.invalidAnnotation }
        if a.kind == .number, !(1...999).contains(a.number) { throw CaptureAnnotationError.invalidAnnotation }
        if a.kind == .freehand {
            guard a.points.count >= 2, a.points.count <= 2_000,
                  a.points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { throw CaptureAnnotationError.invalidAnnotation }
        }
    }
    private static func validateSize(_ size: CGSize) throws {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { throw M0ImageError.invalidMetrics }
    }
    private static func validateLimits(_ limits: M0ImageLimits, extra: Int) throws {
        guard extra >= 0, limits.maximumCount > 0, limits.maximumDimension > 0, limits.maximumSourcePixels > 0,
              limits.maximumOutputPixels > 0, limits.maximumImageBytes > 0 else { throw M0ImageError.invalidMetrics }
    }
    private static func positiveInteger(_ value: Any?) throws -> Int {
        guard let value = value as? NSNumber else { throw CaptureAnnotationError.invalidImageSource }
        let number = value.doubleValue
        guard number.isFinite, number > 0, number < Double(Int.max), number.rounded(.towardZero) == number else { throw CaptureAnnotationError.invalidImageSource }
        return value.intValue
    }
    private static func add(_ values: Int...) throws -> Int {
        var result = 0
        for value in values { let next = result.addingReportingOverflow(value); guard !next.overflow else { throw M0ImageError.arithmeticOverflow }; result = next.partialValue }
        return result
    }
    private static func multiply(_ values: Int...) throws -> Int {
        var result = 1
        for value in values { let next = result.multipliedReportingOverflow(by: value); guard !next.overflow else { throw M0ImageError.arithmeticOverflow }; result = next.partialValue }
        return result
    }
}
