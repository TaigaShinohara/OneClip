import AVFoundation
import CoreVideo
import Foundation

/// 最長（5分）の録画を想定した合成動画で、編集画面の読み込み（キーフレーム・縮小画像）と
/// 書き出し（再エンコードなし・あり）にかかる時間を測る。合否ではなく計測値を出す（T17の補足）。
/// 実画面・画面収録の許可・利用者の保存フォルダには触れない。
@main
@MainActor
struct ClipEditLongExportBench {
    struct Failure: Error, CustomStringConvertible { let description: String }

    /// 録画と同じ書き込み器で、細かい模様が毎フレーム動く合成動画を作る（圧縮しにくい内容）。
    static func makeMovie(at url: URL, width: Int, height: Int, seconds: Int) async throws {
        var generator = SystemRandomNumberGenerator()
        let noise = (0..<(width + height + 64) * 4).map { _ in UInt8.random(in: 0...255, using: &generator) }
        let plan = try RecordingOutputPlan.make(pixelWidth: width, pixelHeight: height, framesPerSecond: 30)
        let writer = try RecordingWriter(url: url, plan: plan, maximumDuration: Double(seconds) + 1)
        let frames = seconds * 30
        for index in 0..<frames {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &buffer)
            guard let buffer else { throw Failure(description: "buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let row = CVPixelBufferGetBytesPerRow(buffer)
                noise.withUnsafeBytes { pattern in
                    for y in 0..<height {
                        let offset = ((y * 7 + index * 13) % (height + 64)) * 4
                        memcpy(base + y * row, pattern.baseAddress! + offset, width * 4)
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            var appended = false
            for _ in 0..<400 {
                if case .appended = writer.append(buffer, at: CMTime(value: CMTimeValue(index), timescale: 30)) {
                    appended = true
                    break
                }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            guard appended else { throw Failure(description: "append \(index)") }
        }
        _ = try await writer.finish(at: CMTime(value: CMTimeValue(frames), timescale: 30))
    }

    static func seconds(since start: Date) -> String { String(format: "%.2fs", Date().timeIntervalSince(start)) }

    static func main() async throws {
        let args = CommandLine.arguments
        let width = args.count > 2 ? Int(args[1])! : 1_600
        let height = args.count > 2 ? Int(args[2])! : 1_000
        let length = args.count > 3 ? Int(args[3])! : 300
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OneClip-ClipEditLongExportBench-\(UUID().uuidString)", isDirectory: true)
        let recordings = root.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = RecordingArchive(directory: recordings)
        let source = recordings.appendingPathComponent("OneClip-recording-bench.mp4")

        var start = Date()
        try await makeMovie(at: source, width: width, height: height, seconds: length)
        let bytes = (try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int) ?? 0
        let duration = try await AVURLAsset(url: source).load(.duration).seconds
        print("SOURCE \(width)x\(height) \(String(format: "%.2f", duration))s \(bytes / 1_048_576)MB written in \(seconds(since: start))")

        start = Date()
        let keyframes = try await ClipExporter.keyframeTimes(asset: AVURLAsset(url: source))
        print("KEYFRAMES \(keyframes.count) in \(seconds(since: start))")
        start = Date()
        let thumbnails = await ClipEditorController.makeThumbnails(url: source, duration: duration)
        print("THUMBNAILS \(thumbnails.count) in \(seconds(since: start))")

        let cases: [(String, [ClipSegment])] = [
            ("trim-end", [ClipSegment(start: 0, end: duration - 10)]),
            ("split-delete-middle", [ClipSegment(start: 0, end: 100), ClipSegment(start: 160, end: duration)]),
            ("trim-start-off-keyframe", [ClipSegment(start: 0.5, end: duration)]),
        ]
        for (name, segments) in cases {
            start = Date()
            let output = try await ClipExportJob().run(source: source, segments: segments, keyframes: keyframes,
                                                       archive: archive, minimumFreeBytes: 0)
            let outLength = try await AVURLAsset(url: output.url).load(.duration).seconds
            let total = segments.reduce(0) { $0 + $1.end - $1.start }
            let ok = abs(outLength - total) < 0.2
            let outBytes = (try FileManager.default.attributesOfItem(atPath: output.url.path)[.size] as? Int) ?? 0
            print("EXPORT \(name) \(outBytes / 1_048_576)MB mode=\(output.mode) \(String(format: "%.2f", outLength))s (expected \(String(format: "%.2f", total))) in \(seconds(since: start)) \(ok ? "OK" : "LENGTH MISMATCH")")
            try? FileManager.default.removeItem(at: output.url)
            guard ok else { throw Failure(description: "length mismatch \(name)") }
        }
        print("PASS long export bench; synthetic movie and temporary folder only")
    }
}
