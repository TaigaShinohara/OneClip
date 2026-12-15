import CoreGraphics
import Foundation

/// R16 / D22 の初期値。テストでは短い上限を渡して境界を確かめる。
struct RecordingLimits: Equatable, Sendable {
    /// 最長の録画時間（秒）。到達したらその時点で停止して確定する。
    var maximumDuration: Double = 300
    /// 開始に必要な空き容量。
    var minimumFreeBytesToStart: Int64 = 2 * 1_024 * 1_024 * 1_024
    /// 録画中にこれを下回ったら停止して確定する。
    var minimumFreeBytesWhileRecording: Int64 = 1 * 1_024 * 1_024 * 1_024
    /// 録画中に空き容量を確かめる間隔（秒）。
    var freeSpaceCheckInterval: Double = 2
    var framesPerSecond: Int = 30
}

/// H.264 の対応寸法（Level 5.2 の最大フレームサイズ）を初期案とする。実測で見直す（D22）。
struct RecordingEncoderLimits: Equatable, Sendable {
    var maximumWidth = 4_096
    var maximumHeight = 4_096
    var maximumPixels = 4_096 * 2_304
}

enum RecordingPlanError: Error, Equatable, Sendable {
    case invalidSize
    /// 縮小しないと録画できない。`factor` は縦横比を保った縮小倍率（0 < factor < 1）。
    case requiresDownscale(factor: Double)
}

/// 取得する寸法と、エンコードする寸法の対応。内容は切り捨てず、奇数の辺だけ右端・下端に余白を足す。
struct RecordingOutputPlan: Equatable, Sendable {
    /// ScreenCaptureKit から受け取る寸法（縮小を選んだ場合は縮小後）。
    let captureWidth: Int
    let captureHeight: Int
    /// エンコードする寸法（偶数）。
    let encodedWidth: Int
    let encodedHeight: Int
    /// 1 なら縮小なし。
    let scaleFactor: Double
    let framesPerSecond: Int
    let averageBitRate: Int

    var isPadded: Bool { captureWidth != encodedWidth || captureHeight != encodedHeight }

    /// 値は初期案。画素数とfpsに比例させ、上限・下限を設ける（4.2）。
    static let minimumBitRate = 2_000_000
    static let maximumBitRate = 40_000_000
    static let bitsPerPixel = 0.12

    static func bitRate(width: Int, height: Int, framesPerSecond: Int) -> Int {
        let raw = Double(width) * Double(height) * Double(framesPerSecond) * bitsPerPixel
        guard raw.isFinite else { return maximumBitRate }
        return min(maximumBitRate, max(minimumBitRate, Int(raw.rounded())))
    }

    /// `allowDownscale` は利用者が「縮小して録画」を選んだ場合だけ true にする。無断で縮小しない。
    static func make(pixelWidth: Int, pixelHeight: Int, framesPerSecond: Int = 30,
                     encoder: RecordingEncoderLimits = .init(),
                     allowDownscale: Bool = false) throws -> RecordingOutputPlan {
        guard pixelWidth > 1, pixelHeight > 1, framesPerSecond > 0 else { throw RecordingPlanError.invalidSize }
        let encodedWidth = pixelWidth + pixelWidth % 2
        let encodedHeight = pixelHeight + pixelHeight % 2
        if fits(width: encodedWidth, height: encodedHeight, encoder: encoder) {
            return RecordingOutputPlan(captureWidth: pixelWidth, captureHeight: pixelHeight,
                                       encodedWidth: encodedWidth, encodedHeight: encodedHeight,
                                       scaleFactor: 1, framesPerSecond: framesPerSecond,
                                       averageBitRate: bitRate(width: encodedWidth, height: encodedHeight,
                                                               framesPerSecond: framesPerSecond))
        }
        guard let (width, height) = downscaled(width: pixelWidth, height: pixelHeight, encoder: encoder) else {
            throw RecordingPlanError.invalidSize
        }
        let factor = Double(width) / Double(pixelWidth)
        guard allowDownscale else { throw RecordingPlanError.requiresDownscale(factor: factor) }
        // 縮小する場合は偶数の寸法で取得し、余白を足さない。
        return RecordingOutputPlan(captureWidth: width, captureHeight: height,
                                   encodedWidth: width, encodedHeight: height,
                                   scaleFactor: factor, framesPerSecond: framesPerSecond,
                                   averageBitRate: bitRate(width: width, height: height,
                                                           framesPerSecond: framesPerSecond))
    }

    static func fits(width: Int, height: Int, encoder: RecordingEncoderLimits) -> Bool {
        let area = width.multipliedReportingOverflow(by: height)
        return width <= encoder.maximumWidth && height <= encoder.maximumHeight
            && !area.overflow && area.partialValue <= encoder.maximumPixels
    }

    /// 縦横比を保ち、偶数で上限に収まる最大の寸法。
    static func downscaled(width: Int, height: Int, encoder: RecordingEncoderLimits) -> (Int, Int)? {
        var factor = downscaleFactor(width: width, height: height, encoder: encoder)
        for _ in 0..<1_000 {
            let w = Int((Double(width) * factor).rounded(.down)) / 2 * 2
            let h = Int((Double(height) * factor).rounded(.down)) / 2 * 2
            guard w >= 2, h >= 2 else { return nil }
            if fits(width: w, height: h, encoder: encoder) { return (w, h) }
            factor *= 0.999
        }
        return nil
    }

    /// 1 以上なら縮小不要。
    static func downscaleFactor(width: Int, height: Int, encoder: RecordingEncoderLimits) -> Double {
        let w = Double(width), h = Double(height)
        let byWidth = Double(encoder.maximumWidth) / w
        let byHeight = Double(encoder.maximumHeight) / h
        let byArea = (Double(encoder.maximumPixels) / (w * h)).squareRoot()
        return min(1, byWidth, byHeight, byArea)
    }
}

/// 録画が止まった理由。画面の内容は含めない。
enum RecordingStopReason: String, Equatable, Sendable {
    case user
    case durationLimit
    case diskSpace
    /// ロック・スリープ・セッション離脱・画面構成の変更（D06／D22）。
    case environmentChanged
    /// ScreenCaptureKit のストリームが止まった。
    case sourceStopped

    /// 利用者へ示す理由。自分で止めた場合は表示しない。
    var notice: String? {
        switch self {
        case .user: return nil
        case .durationLimit: return "最長の録画時間（5分）に達したため、録画を停止しました。"
        case .diskSpace: return "空き容量が少なくなったため、録画を停止しました。"
        case .environmentChanged: return "スリープやロックなどで画面の状態が変わったため、録画を停止しました。"
        case .sourceStopped: return "画面の取得が止まったため、録画を停止しました。"
        }
    }
}

/// 固定のコードだけを持ち、フレームワークのエラー文や画面の内容は持たない。
enum RecordingError: String, Error, Equatable, Sendable {
    case busy
    case insufficientSpace
    case requiresDownscale
    case invalidSelection
    case permissionRequired
    case displayChanged
    case selfApplicationMissing
    case shareableContentUnavailable
    case archiveUnavailable
    case notPermitted
    case writerFailed
    case sourceFailed
    case noFrames
    case cancelled
}
