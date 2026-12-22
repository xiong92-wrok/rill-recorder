import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import Vision

enum MediaProcessingError: LocalizedError {
    case noVideoTrack
    case writerSetup(String)
    case readerSetup(String)
    case exportFailed(String)
    case noSpeechRemoved

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "该文件没有可处理的视频画面。"
        case .writerSetup(let detail): return "无法创建输出视频：\(detail)"
        case .readerSetup(let detail): return "无法读取源视频：\(detail)"
        case .exportFailed(let detail): return "视频处理失败：\(detail)"
        case .noSpeechRemoved: return "没有检测到足够长的静音段，未生成粗剪副本。"
        }
    }
}

enum RedactionStyle: String, CaseIterable, Identifiable {
    case opaque
    case blur

    var id: String { rawValue }
    var title: String { self == .opaque ? "实心遮挡" : "高斯模糊" }
}

struct SensitiveTextDetector {
    private static let patterns: [String] = [
        #"(?<!\d)(?:\+?86[- ]?)?1[3-9]\d{9}(?!\d)"#,
        #"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[0-9Xx](?!\d)"#,
        #"(?<!\d)(?:\d[ -]?){16,19}(?!\d)"#,
        #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#,
        #"(?:sk-[A-Za-z0-9_-]{12,}|AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{20,}|pat_[A-Za-z0-9_-]{12,})"#
    ]

    private static let regexes: [NSRegularExpression] = patterns.compactMap {
        try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
    }

    static func containsSensitiveData(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regexes.contains { $0.firstMatch(in: text, options: [], range: range) != nil }
    }
}

struct MaskKeyframe: Sendable {
    let time: Double
    let rectangles: [CGRect]
}

struct RedactionSummary: Codable, Sendable {
    let durationSeconds: Double
    let detectedRegions: Int
    let maskedFrames: Int
    let sampledKeyframes: Int
}

enum PrivacyRedactor {
    static func redact(
        sourceURL: URL,
        outputURL: URL,
        style: RedactionStyle = .opaque,
        progress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
    ) async throws -> RedactionSummary {
        try await Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: sourceURL)
            guard let videoTrack = asset.tracks(withMediaType: .video).first else {
                throw MediaProcessingError.noVideoTrack
            }
            let durationSeconds = max(0, CMTimeGetSeconds(asset.duration))
            guard durationSeconds > 0.05 else {
                throw MediaProcessingError.readerSetup("视频时长无效。")
            }

            progress(0.03, "正在按时间点扫描画面文字…")
            let detections = try scanSensitiveRegions(asset: asset, videoTrack: videoTrack, durationSeconds: durationSeconds) { value in
                progress(0.03 + value * 0.42, "正在扫描敏感文字 \(Int(value * 100))%…")
            }
            let detectedRegions = detections.reduce(0) { $0 + $1.rectangles.count }

            progress(0.48, "正在生成遮挡后的视频副本…")
            let maskedFrames = try MediaExportJob(
                sourceURL: sourceURL,
                outputURL: outputURL,
                keyframes: detections,
                removedRanges: [],
                style: style,
                progressContext: "正在写入遮挡画面",
                progress: { value, message in progress(0.48 + value * 0.48, message) }
            ).run()
            progress(1, "隐私打码完成")
            return RedactionSummary(
                durationSeconds: durationSeconds,
                detectedRegions: detectedRegions,
                maskedFrames: maskedFrames,
                sampledKeyframes: detections.count
            )
        }.value
    }

    private static func scanSensitiveRegions(
        asset: AVAsset,
        videoTrack: AVAssetTrack,
        durationSeconds: Double,
        progress: @escaping @Sendable (Double) -> Void
    ) throws -> [MaskKeyframe] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = false
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let step = 0.75
        let sampleCount = max(1, Int(ceil(durationSeconds / step)))
        var keyframes: [MaskKeyframe] = []
        keyframes.reserveCapacity(sampleCount)

        for index in 0..<sampleCount {
            if Task.isCancelled { throw CancellationError() }
            let seconds = min(max(0, Double(index) * step), max(0, durationSeconds - 0.03))
            let requested = CMTime(seconds: seconds, preferredTimescale: 600)
            let image: CGImage
            do {
                image = try generator.copyCGImage(at: requested, actualTime: nil)
            } catch {
                keyframes.append(MaskKeyframe(time: seconds, rectangles: []))
                progress(Double(index + 1) / Double(sampleCount))
                continue
            }

            let candidates: [(text: String, boundingBox: CGRect)]
            do {
                candidates = try recognizeTextCandidates(in: image)
            } catch {
                throw MediaProcessingError.exportFailed("本机文字识别服务不可用：\(error.localizedDescription)")
            }
            keyframes.append(MaskKeyframe(time: seconds, rectangles: sensitiveRectangles(from: candidates, image: image)))
            progress(Double(index + 1) / Double(sampleCount))
        }
        return keyframes
    }

    static func detectSensitiveRectangles(in image: CGImage) -> [CGRect] {
        let candidates = (try? recognizeTextCandidates(in: image)) ?? []
        return sensitiveRectangles(from: candidates, image: image)
    }

    private static func sensitiveRectangles(
        from candidates: [(text: String, boundingBox: CGRect)],
        image: CGImage
    ) -> [CGRect] {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        var rectangles: [CGRect] = []
        for candidate in candidates {
            guard SensitiveTextDetector.containsSensitiveData(candidate.text) else { continue }
            let box = candidate.boundingBox
            let pixelRect = CGRect(
                x: box.minX * width,
                y: box.minY * height,
                width: box.width * width,
                height: box.height * height
            ).insetBy(dx: -10, dy: -8).intersection(CGRect(x: 0, y: 0, width: width, height: height))
            if !pixelRect.isNull, pixelRect.width > 2, pixelRect.height > 2 {
                rectangles.append(pixelRect)
            }
        }
        return merge(rectangles)
    }

    static func recognizeTextCandidates(in image: CGImage) throws -> [(text: String, boundingBox: CGRect)] {
        var lastError: Error?
        for languages in [["zh-Hans", "en-US"], ["en-US"], ["zh-Hans"]] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = languages
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0.008
            do {
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                return (request.results ?? []).compactMap { observation in
                    guard let candidate = observation.topCandidates(1).first else { return nil }
                    return (candidate.string, observation.boundingBox)
                }
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return []
    }

    static func maskedImage(_ image: CGImage, rectangles: [CGRect], style: RedactionStyle) -> CGImage? {
        let extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        if style == .opaque {
            guard let context = CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            context.draw(image, in: extent)
            context.setFillColor(CGColor(red: 0.015, green: 0.02, blue: 0.04, alpha: 1))
            for rectangle in rectangles {
                context.fill(rectangle.intersection(extent))
            }
            return context.makeImage()
        }
        var output = CIImage(cgImage: image)
        for rectangle in rectangles {
            let rect = rectangle.intersection(extent)
            guard !rect.isNull, rect.width > 1, rect.height > 1 else { continue }
            let overlay = output.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 24]).cropped(to: rect)
            output = overlay.composited(over: output)
        }
        return CIContext(options: [.cacheIntermediates: false]).createCGImage(output, from: extent)
    }

    private static func merge(_ rectangles: [CGRect]) -> [CGRect] {
        var merged: [CGRect] = []
        for rectangle in rectangles {
            if let index = merged.firstIndex(where: { $0.insetBy(dx: -8, dy: -8).intersects(rectangle) }) {
                merged[index] = merged[index].union(rectangle)
            } else {
                merged.append(rectangle)
            }
        }
        return merged
    }
}

struct SmartCutSummary: Codable, Sendable {
    let originalDurationSeconds: Double
    let removedDurationSeconds: Double
    let removedSegmentCount: Int
}

enum SmartCutter {
    static func trimSilence(
        sourceURL: URL,
        outputURL: URL,
        thresholdDB: Double = -42,
        minimumSilenceSeconds: Double = 0.7,
        progress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
    ) async throws -> SmartCutSummary {
        try await Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: sourceURL)
            guard let videoTrack = asset.tracks(withMediaType: .video).first else {
                throw MediaProcessingError.noVideoTrack
            }
            let assetDuration = max(0, CMTimeGetSeconds(asset.duration))

            progress(0.03, "正在提取音轨以检测静音段…")
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("RillRecorder-cut-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try await AudioExtractor.extractPCM16KWave(from: sourceURL, to: temporary)
            progress(0.25, "正在分析静音段…")

            let plan = try SilenceAnalyzer.removedRanges(
                in: temporary,
                thresholdDB: thresholdDB,
                minimumSilenceSeconds: minimumSilenceSeconds,
                totalDuration: assetDuration
            )
            guard !plan.removedRanges.isEmpty, plan.removedDurationSeconds > 0.35 else {
                throw MediaProcessingError.noSpeechRemoved
            }

            progress(0.35, "正在生成去除长停顿的精简副本…")
            _ = try MediaExportJob(
                sourceURL: sourceURL,
                outputURL: outputURL,
                keyframes: [],
                removedRanges: plan.removedRanges,
                style: .opaque,
                progressContext: "正在重排精简时间轴",
                progress: { value, message in progress(0.35 + value * 0.62, message) }
            ).run()
            progress(1, "智能粗剪完成")
            return SmartCutSummary(
                originalDurationSeconds: assetDuration,
                removedDurationSeconds: plan.removedDurationSeconds,
                removedSegmentCount: plan.removedRanges.count
            )
        }.value
    }
}

struct SilencePlan: Sendable {
    let removedRanges: [CMTimeRange]
    let removedDurationSeconds: Double
}

enum SilenceAnalyzer {
    static func removedRanges(
        in waveURL: URL,
        thresholdDB: Double,
        minimumSilenceSeconds: Double,
        totalDuration: Double
    ) throws -> SilencePlan {
        let data = try Data(contentsOf: waveURL)
        guard let wave = WavePCM16(data: data), wave.sampleRate > 0, wave.channels > 0 else {
            throw MediaProcessingError.readerSetup("无法解析音轨的 WAV 数据。")
        }

        let bytesPerFrame = wave.channels * 2
        let frameCount = wave.pcm.count / bytesPerFrame
        let windowFrames = max(1, Int(Double(wave.sampleRate) * 0.02))
        let windowSeconds = Double(windowFrames) / Double(wave.sampleRate)
        var silentWindows: [Bool] = []
        silentWindows.reserveCapacity(frameCount / windowFrames + 1)

        var cursor = 0
        while cursor < frameCount {
            let end = min(frameCount, cursor + windowFrames)
            var sumSquares = 0.0
            var samples = 0
            for frame in cursor..<end {
                for channel in 0..<wave.channels {
                    let offset = frame * bytesPerFrame + channel * 2
                    let raw = UInt16(wave.pcm[offset]) | UInt16(wave.pcm[offset + 1]) << 8
                    let value = Double(Int16(bitPattern: raw)) / 32768.0
                    sumSquares += value * value
                    samples += 1
                }
            }
            let rms = samples > 0 ? sqrt(sumSquares / Double(samples)) : 0
            let db = rms > 0 ? 20 * log10(rms) : -120
            silentWindows.append(db < thresholdDB)
            cursor = end
        }

        var spans: [(start: Double, end: Double)] = []
        var index = 0
        while index < silentWindows.count {
            guard silentWindows[index] else {
                index += 1
                continue
            }
            let startIndex = index
            while index + 1 < silentWindows.count, silentWindows[index + 1] { index += 1 }
            let endIndex = index
            var start = Double(startIndex) * windowSeconds
            var end = min(totalDuration, Double(endIndex + 1) * windowSeconds)
            if start <= 0.05 { start = 0 }
            if end >= totalDuration - 0.05 { end = totalDuration }

            // Keep a short natural pause on both sides so speech tails are not clipped.
            let padding = min(0.14, (end - start) * 0.2)
            if start > 0 { start += padding }
            if end < totalDuration { end -= padding }
            if end - start >= minimumSilenceSeconds {
                spans.append((start, end))
            }
            index += 1
        }

        var merged: [(start: Double, end: Double)] = []
        for span in spans {
            if let last = merged.last, span.start - last.end < 0.08 {
                merged[merged.count - 1].end = max(last.end, span.end)
            } else {
                merged.append(span)
            }
        }

        let maximumRemoval = max(0, totalDuration - 0.5)
        var ranges: [CMTimeRange] = []
        var removed = 0.0
        for span in merged where removed < maximumRemoval {
            let clampedEnd = min(span.end, span.start + (maximumRemoval - removed))
            if clampedEnd - span.start >= minimumSilenceSeconds {
                let range = CMTimeRange(
                    start: CMTime(seconds: span.start, preferredTimescale: 48_000),
                    duration: CMTime(seconds: clampedEnd - span.start, preferredTimescale: 48_000)
                )
                ranges.append(range)
                removed += cmTimeSeconds(range.duration)
            }
        }
        return SilencePlan(removedRanges: ranges, removedDurationSeconds: removed)
    }
}

private struct WavePCM16 {
    let channels: Int
    let sampleRate: Int
    let pcm: Data

    init?(data: Data) {
        guard data.count >= 44, data.ascii(0, 4) == "RIFF", data.ascii(8, 4) == "WAVE" else { return nil }
        var offset = 12
        var channels = 0
        var sampleRate = 0
        var bits = 0
        var pcm: Data?
        while offset + 8 <= data.count {
            let id = data.ascii(offset, 4)
            let size = Int(data.uint32LE(offset + 4))
            let body = offset + 8
            guard body <= data.count else { break }
            if id == "fmt ", size >= 16, body + 16 <= data.count {
                channels = Int(data.uint16LE(body + 2))
                sampleRate = Int(data.uint32LE(body + 4))
                bits = Int(data.uint16LE(body + 14))
            } else if id == "data" {
                let length = min(size, data.count - body)
                pcm = data.subdata(in: body..<(body + length))
                break
            }
            offset = body + size + (size % 2)
        }
        guard channels > 0, sampleRate > 0, bits == 16, let pcm else { return nil }
        self.channels = channels
        self.sampleRate = sampleRate
        self.pcm = pcm
    }
}

private extension Data {
    func ascii(_ offset: Int, _ length: Int) -> String {
        guard offset >= 0, offset + length <= count else { return "" }
        return String(decoding: self[offset..<(offset + length)], as: UTF8.self)
    }

    func uint16LE(_ offset: Int) -> UInt16 {
        UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func uint32LE(_ offset: Int) -> UInt32 {
        UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }
}

private func cmTimeSeconds(_ time: CMTime) -> Double {
    let value = CMTimeGetSeconds(time)
    return value.isFinite ? max(0, value) : 0
}

private final class MediaExportJob: @unchecked Sendable {
    private let sourceURL: URL
    private let outputURL: URL
    private let keyframes: [MaskKeyframe]
    private let removedRanges: [(start: Double, end: Double)]
    private let style: RedactionStyle
    private let progressContext: String
    private let progress: @Sendable (Double, String) -> Void

    private let asset: AVURLAsset
    private let videoTrack: AVAssetTrack
    private let audioTrack: AVAssetTrack?
    private let timelineStart: Double
    private let totalDuration: Double
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private let videoReader: AVAssetReader
    private let videoOutput: AVAssetReaderTrackOutput
    private let audioReader: AVAssetReader?
    private let audioOutput: AVAssetReaderTrackOutput?
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let stateLock = NSLock()
    private var firstError: Error?
    private var totalFrames = 0

    init(
        sourceURL: URL,
        outputURL: URL,
        keyframes: [MaskKeyframe],
        removedRanges: [CMTimeRange],
        style: RedactionStyle,
        progressContext: String,
        progress: @escaping @Sendable (Double, String) -> Void
    ) throws {
        self.sourceURL = sourceURL
        self.outputURL = outputURL
        self.keyframes = keyframes
        self.removedRanges = removedRanges.map { (cmTimeSeconds($0.start), cmTimeSeconds($0.start) + cmTimeSeconds($0.duration)) }
        self.style = style
        self.progressContext = progressContext
        self.progress = progress

        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = asset.tracks(withMediaType: .video).first else { throw MediaProcessingError.noVideoTrack }
        self.asset = asset
        self.videoTrack = videoTrack
        self.audioTrack = asset.tracks(withMediaType: .audio).first
        self.timelineStart = cmTimeSeconds(videoTrack.timeRange.start)
        self.totalDuration = max(0, cmTimeSeconds(asset.duration) - timelineStart)

        let width = max(2, Int(abs(videoTrack.naturalSize.width).rounded())) & ~1
        let height = max(2, Int(abs(videoTrack.naturalSize.height).rounded())) & ~1
        try? FileManager.default.removeItem(at: outputURL)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        } catch {
            throw MediaProcessingError.writerSetup(error.localizedDescription)
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: min(24_000_000, max(4_000_000, width * height * 5)),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: 30
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = videoTrack.preferredTransform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
        )
        guard writer.canAdd(videoInput) else { throw MediaProcessingError.writerSetup("视频编码输入被拒绝。") }
        writer.add(videoInput)
        self.writer = writer
        self.videoInput = videoInput
        self.adaptor = adaptor

        let videoReader: AVAssetReader
        do { videoReader = try AVAssetReader(asset: asset) } catch { throw MediaProcessingError.readerSetup(error.localizedDescription) }
        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        videoOutput.alwaysCopiesSampleData = false
        guard videoReader.canAdd(videoOutput) else { throw MediaProcessingError.readerSetup("无法解码视频画面。") }
        videoReader.add(videoOutput)
        self.videoReader = videoReader
        self.videoOutput = videoOutput

        if let audioTrack {
            let audioReader = try AVAssetReader(asset: asset)
            let audioOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            audioOutput.alwaysCopiesSampleData = false
            guard audioReader.canAdd(audioOutput) else { throw MediaProcessingError.readerSetup("无法解码音轨。") }
            audioReader.add(audioOutput)
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48_000,
                AVEncoderBitRateKey: 192_000
            ])
            audioInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(audioInput) else { throw MediaProcessingError.writerSetup("音频编码输入被拒绝。") }
            writer.add(audioInput)
            self.audioReader = audioReader
            self.audioOutput = audioOutput
            self.audioInput = audioInput
        } else {
            self.audioReader = nil
            self.audioOutput = nil
            self.audioInput = nil
        }
    }

    func run() throws -> Int {
        guard videoReader.startReading() else {
            throw MediaProcessingError.readerSetup(videoReader.error?.localizedDescription ?? "无法启动视频读取。")
        }
        if let audioReader, !audioReader.startReading() {
            throw MediaProcessingError.readerSetup(audioReader.error?.localizedDescription ?? "无法启动音轨读取。")
        }
        guard writer.startWriting() else {
            throw MediaProcessingError.writerSetup(writer.error?.localizedDescription ?? "编码器没有启动。")
        }
        writer.startSession(atSourceTime: .zero)

        let group = DispatchGroup()
        let videoQueue = DispatchQueue(label: "app.rillrecorder.export.video", qos: .userInitiated)
        let audioQueue = DispatchQueue(label: "app.rillrecorder.export.audio", qos: .userInitiated)

        group.enter()
        videoQueue.async { [self] in
            pumpVideo(on: videoQueue) { group.leave() }
        }
        if audioInput != nil, let audioOutput {
            group.enter()
            audioQueue.async { [self] in
                pumpAudio(output: audioOutput, on: audioQueue) { group.leave() }
            }
        }
        group.wait()

        stateLock.lock()
        let error = firstError
        let frames = totalFrames
        stateLock.unlock()
        if let error {
            videoReader.cancelReading()
            audioReader?.cancelReading()
            writer.cancelWriting()
            throw error
        }

        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        semaphore.wait()
        guard writer.status == .completed else {
            throw MediaProcessingError.exportFailed(writer.error?.localizedDescription ?? "输出文件未封存完成。")
        }
        return frames
    }

    private func pumpVideo(on queue: DispatchQueue, completion: @escaping @Sendable () -> Void) {
        var lastOutput = -Double.greatestFiniteMagnitude
        videoInput.requestMediaDataWhenReady(on: queue) { [self] in
            while videoInput.isReadyForMoreMediaData {
                if videoReader.status == .failed || videoReader.status == .cancelled {
                    record(videoReader.error ?? MediaProcessingError.exportFailed("视频读取中断。"))
                    videoInput.markAsFinished()
                    completion()
                    return
                }
                guard let sample = videoOutput.copyNextSampleBuffer() else {
                    videoInput.markAsFinished()
                    completion()
                    return
                }
                let outputSeconds = mappedTime(for: sample, lastOutput: &lastOutput)
                guard outputSeconds >= 0 else { continue }
                do {
                    let masked = nearestMasks(at: sourceTime(sample))
                    let outputPTS = CMTime(seconds: outputSeconds, preferredTimescale: 48_000)
                    if masked.isEmpty {
                        guard let timed = copyTiming(sample, presentationTime: outputPTS) else { continue }
                        if !videoInput.append(timed) {
                            throw writer.error ?? MediaProcessingError.exportFailed("写入视频帧失败。")
                        }
                    } else {
                        guard let sourcePixel = CMSampleBufferGetImageBuffer(sample) else { continue }
                        let rendered = try renderMasked(pixelBuffer: sourcePixel, rectangles: masked)
                        guard adaptor.append(rendered, withPresentationTime: outputPTS) else {
                            throw writer.error ?? MediaProcessingError.exportFailed("写入遮挡帧失败。")
                        }
                        stateLock.lock(); totalFrames += 1; stateLock.unlock()
                    }
                    reportProgress(CMTimeGetSeconds(outputPTS))
                } catch {
                    record(error)
                    videoInput.markAsFinished()
                    completion()
                    return
                }
            }
        }
    }

    private func pumpAudio(
        output: AVAssetReaderTrackOutput,
        on queue: DispatchQueue,
        completion: @escaping @Sendable () -> Void
    ) {
        guard let audioInput, let audioReader else {
            completion()
            return
        }
        var lastOutput = -Double.greatestFiniteMagnitude
        audioInput.requestMediaDataWhenReady(on: queue) { [self] in
            while audioInput.isReadyForMoreMediaData {
                if audioReader.status == .failed || audioReader.status == .cancelled {
                    record(audioReader.error ?? MediaProcessingError.exportFailed("音轨读取中断。"))
                    audioInput.markAsFinished()
                    completion()
                    return
                }
                guard let sample = output.copyNextSampleBuffer() else {
                    audioInput.markAsFinished()
                    completion()
                    return
                }
                let outputSeconds = mappedTime(for: sample, lastOutput: &lastOutput)
                guard outputSeconds >= 0 else { continue }
                let outputPTS = CMTime(seconds: outputSeconds, preferredTimescale: 48_000)
                guard let timed = copyTiming(sample, presentationTime: outputPTS) else { continue }
                if !audioInput.append(timed) {
                    record(writer.error ?? MediaProcessingError.exportFailed("写入音频采样失败。"))
                    audioInput.markAsFinished()
                    completion()
                    return
                }
            }
        }
    }

    private func sourceTime(_ sample: CMSampleBuffer) -> Double {
        cmTimeSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) - timelineStart
    }

    private func mappedTime(for sample: CMSampleBuffer, lastOutput: inout Double) -> Double {
        let pts = cmTimeSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
        let duration = cmTimeSeconds(CMSampleBufferGetDuration(sample))
        let relative = pts - timelineStart
        let midpoint = relative + duration * 0.5
        if relative < -0.25 { return -1 }
        if isRemoved(relative) || isRemoved(midpoint) { return -1 }
        let mapped = max(0, relative - removedBefore(relative))
        let minimumStep = 1.0 / 48_000.0
        let stable = max(mapped, lastOutput + minimumStep)
        lastOutput = stable
        return stable
    }

    private func isRemoved(_ time: Double) -> Bool {
        removedRanges.contains { time >= $0.start && time < $0.end }
    }

    private func removedBefore(_ time: Double) -> Double {
        removedRanges.reduce(0) { partial, range in
            guard time > range.start else { return partial }
            return partial + max(0, min(time, range.end) - range.start)
        }
    }

    private func nearestMasks(at time: Double) -> [CGRect] {
        guard !keyframes.isEmpty else { return [] }
        guard let nearest = keyframes.min(by: { abs($0.time - time) < abs($1.time - time) }) else { return [] }
        return nearest.rectangles
    }

    private func renderMasked(pixelBuffer: CVPixelBuffer, rectangles: [CGRect]) throws -> CVPixelBuffer {
        guard let pool = adaptor.pixelBufferPool else {
            throw MediaProcessingError.exportFailed("像素缓冲池尚未建立。")
        }
        var destination: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destination)
        guard status == kCVReturnSuccess, let destination else {
            throw MediaProcessingError.exportFailed("无法分配输出视频帧。")
        }
        let extent = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(destination), height: CVPixelBufferGetHeight(destination))
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        for rectangle in rectangles {
            let rect = rectangle.intersection(extent)
            guard !rect.isNull, rect.width > 1, rect.height > 1 else { continue }
            let overlay: CIImage
            if style == .opaque {
                overlay = CIImage(color: CIColor(red: 0.015, green: 0.02, blue: 0.04, alpha: 1)).cropped(to: rect)
            } else {
                overlay = image.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 24]).cropped(to: rect)
            }
            image = overlay.composited(over: image)
        }
        ciContext.render(image, to: destination, bounds: extent, colorSpace: CGColorSpaceCreateDeviceRGB())
        return destination
    }

    private func copyTiming(_ sample: CMSampleBuffer, presentationTime: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sample),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sample,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &copy
        )
        return status == noErr ? copy : nil
    }

    private func record(_ error: Error) {
        stateLock.lock()
        if firstError == nil { firstError = error }
        stateLock.unlock()
        videoReader.cancelReading()
        audioReader?.cancelReading()
    }

    private func reportProgress(_ seconds: Double) {
        guard totalDuration > 0 else { return }
        let ratio = min(0.99, max(0, seconds / totalDuration))
        progress(ratio, "\(progressContext) \(Int(ratio * 100))%…")
    }
}
