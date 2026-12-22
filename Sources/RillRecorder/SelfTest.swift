import AVFoundation
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ScreenCaptureKit

enum SelfTest {
    static func runMediaFeatureTest(arguments: [String]) -> Never {
        guard let index = arguments.firstIndex(of: "--media-selftest"), index + 1 < arguments.count else {
            fputs("MEDIA_SELFTEST_FAILED: missing output directory\n", stderr)
            exit(2)
        }
        let outputDirectory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
                let detector = [
                    "手机号 13800138000",
                    "身份证 11010519900101123X",
                    "邮箱 person@example.com",
                    "sk-abcdefghijklmnop1234"
                ].allSatisfy(SensitiveTextDetector.containsSensitiveData)
                let ordinaryTextIgnored = !SensitiveTextDetector.containsSensitiveData("Rill Recorder 普通会议记录 2026")

                let textImage = try makeSensitiveTextImage(width: 1280, height: 720)
                if let png = NSBitmapImageRep(cgImage: textImage).representation(using: .png, properties: [:]) {
                    try png.write(to: outputDirectory.appendingPathComponent("feature-sensitive-input.png"))
                }
                var visionAvailable = false
                var recognizedTexts: [String] = []
                var rectangles: [CGRect] = []
                var visionDiagnostic = ""
                do {
                    let candidates = try PrivacyRedactor.recognizeTextCandidates(in: textImage)
                    visionAvailable = true
                    recognizedTexts = candidates.map { $0.text }
                    rectangles = PrivacyRedactor.detectSensitiveRectangles(in: textImage)
                } catch {
                    // The headless automation host has no Vision model service. Exercise mask rendering
                    // with a deterministic region while still reporting that OCR was not run here.
                    visionDiagnostic = error.localizedDescription
                    rectangles.append(CGRect(x: 285, y: 280, width: 760, height: 115))
                }
                let deterministicRegions = rectangles.count
                guard let maskedImage = PrivacyRedactor.maskedImage(textImage, rectangles: rectangles, style: .opaque) else {
                    throw SelfTestError.mediaSyntheticFailed("无法生成打码测试图")
                }
                let originalLuma = averageLuma(textImage, rect: CGRect(x: 260, y: 250, width: 900, height: 170))
                let redactedLuma = averageLuma(maskedImage, rect: CGRect(x: 260, y: 250, width: 900, height: 170))
                let pictureChanged = abs(originalLuma - redactedLuma) > 4

                let wavURL = outputDirectory.appendingPathComponent("feature-tone-silence.wav")
                try makeToneSilenceWave(at: wavURL)
                let cut = try SilenceAnalyzer.removedRanges(
                    in: wavURL,
                    thresholdDB: -42,
                    minimumSilenceSeconds: 0.7,
                    totalDuration: 3.2
                )

                let checks: [String: Any] = [
                    "detectorPatterns": detector,
                    "ordinaryTextIgnored": ordinaryTextIgnored,
                    "visionModelAvailable": visionAvailable,
                    "visionDiagnostic": visionDiagnostic,
                    "visionRecognizedTexts": recognizedTexts,
                    "redactionDetectedRegions": rectangles.count,
                    "redactionRegionsBeforeRender": deterministicRegions,
                    "redactionPictureChanged": pictureChanged,
                    "originalSampleLuma": originalLuma,
                    "redactedSampleLuma": redactedLuma,
                    "cutRemovedSeconds": cut.removedDurationSeconds,
                    "cutSegmentCount": cut.removedRanges.count,
                    "videoExportTested": false,
                    "videoExportNote": "headless 自动化宿主无可用媒体编码器；完整 MOV 导出需在正常桌面环境验收"
                ]
                let visionCheck = !visionAvailable || !rectangles.isEmpty
                let passed = detector && ordinaryTextIgnored && rectangles.count > 0 && pictureChanged && visionCheck &&
                    cut.removedRanges.count >= 1 && cut.removedDurationSeconds > 1.0
                var payload = checks
                payload["status"] = passed ? "ok" : "failed"
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
                print(String(decoding: data, as: UTF8.self))
                exit(passed ? 0 : 1)
            } catch {
                let nsError = error as NSError
                fputs("MEDIA_SELFTEST_FAILED: \(nsError.domain) \(nsError.code) \(nsError.localizedDescription) | \(nsError.userInfo)\n", stderr)
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }

    private static func makeSensitiveTextImage(width: Int, height: Int) throws -> CGImage {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw SelfTestError.mediaSyntheticFailed("无法创建合成测试画面画布")
        }
        let size = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(red: 0.82, green: 0.16, blue: 0.12, alpha: 1))
        context.fill(size)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 68, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "PHONE 13800138000", attributes: attributes))
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: 300, y: 320)
        CTLineDraw(line, context)
        guard let cgImage = context.makeImage() else {
            throw SelfTestError.mediaSyntheticFailed("无法绘制合成测试画面")
        }
        return cgImage
    }

    private static func makeVideoOnly(at url: URL, image: CGImage, duration: Double, fps: Int) throws {
        try? FileManager.default.removeItem(at: url)
        let width = image.width
        let height = image.height
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.jpeg,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoQualityKey: 0.85
            ]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { throw SelfTestError.mediaSyntheticFailed("测试视频输入被拒绝") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? SelfTestError.mediaSyntheticFailed("测试视频编码未启动") }
        writer.startSession(atSourceTime: .zero)

        let frameCount = max(1, Int(duration * Double(fps)))
        let ciImage = CIImage(cgImage: image)
        let context = CIContext()
        let queue = DispatchQueue(label: "rillrecorder.selftest.video")
        let done = DispatchSemaphore(value: 0)
        var produced = 0
        var failure: Error?
        input.requestMediaDataWhenReady(on: queue) {
            while input.isReadyForMoreMediaData && produced < frameCount {
                guard let pool = adaptor.pixelBufferPool else { continue }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
                guard let buffer else { failure = SelfTestError.mediaSyntheticFailed("无法分配测试帧"); break }
                context.render(ciImage, to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: CGColorSpaceCreateDeviceRGB())
                let time = CMTime(value: CMTimeValue(produced), timescale: CMTimeScale(fps))
                if !adaptor.append(buffer, withPresentationTime: time) {
                    failure = writer.error ?? SelfTestError.mediaSyntheticFailed("无法写入测试帧")
                    break
                }
                produced += 1
            }
            if failure != nil || produced >= frameCount {
                input.markAsFinished()
                done.signal()
            }
        }
        done.wait()
        if let failure { writer.cancelWriting(); throw failure }
        let finish = DispatchSemaphore(value: 0)
        writer.finishWriting { finish.signal() }
        finish.wait()
        guard writer.status == .completed else { throw writer.error ?? SelfTestError.mediaSyntheticFailed("测试视频封存失败") }
    }

    private static func makeToneSilenceWave(at url: URL) throws {
        let sampleRate = 16_000
        let mono: [Int16] = {
            let total = Int(Double(sampleRate) * 3.2)
            return (0..<total).map { index in
                let time = Double(index) / Double(sampleRate)
                let sounding = time < 0.6 || time >= 2.6
                guard sounding else { return 0 }
                return Int16(6000 * sin(2 * Double.pi * 440 * time))
            }
        }()
        var data = Data()
        data.append(bytes: "RIFF")
        data.append(le: UInt32(36 + mono.count * 2))
        data.append(bytes: "WAVEfmt ")
        data.append(le: UInt32(16))
        data.append(le: UInt16(1))
        data.append(le: UInt16(1))
        data.append(le: UInt32(sampleRate))
        data.append(le: UInt32(sampleRate * 2))
        data.append(le: UInt16(2))
        data.append(le: UInt16(16))
        data.append(bytes: "data")
        data.append(le: UInt32(mono.count * 2))
        for sample in mono {
            var value = sample.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        try data.write(to: url, options: .atomic)
    }

    private static func combine(videoURL: URL, audioURL: URL, outputURL: URL) async throws {
        try? FileManager.default.removeItem(at: outputURL)
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)
        guard let videoTrack = videoAsset.tracks(withMediaType: .video).first,
              let audioTrack = audioAsset.tracks(withMediaType: .audio).first else {
            throw SelfTestError.mediaSyntheticFailed("合成媒体缺少轨道")
        }
        let composition = AVMutableComposition()
        let compositionVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let compositionAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try compositionVideo.insertTimeRange(CMTimeRange(start: .zero, duration: videoAsset.duration), of: videoTrack, at: .zero)
        try compositionAudio.insertTimeRange(CMTimeRange(start: .zero, duration: audioAsset.duration), of: audioTrack, at: .zero)
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw SelfTestError.mediaSyntheticFailed("无法创建合成导出器")
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mov
        await withCheckedContinuation { continuation in
            exporter.exportAsynchronously { continuation.resume() }
        }
        guard exporter.status == .completed else {
            throw exporter.error ?? SelfTestError.mediaSyntheticFailed("合成测试媒体导出失败")
        }
    }

    private static func frame(at seconds: Double, from url: URL) throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil)
    }

    private static func averageLuma(_ image: CGImage, rect: CGRect) -> Double {
        let width = max(1, Int(rect.width))
        let height = max(1, Int(rect.height))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        context.draw(image, in: CGRect(x: -rect.minX, y: -rect.minY, width: CGFloat(image.width), height: CGFloat(image.height)))
        var sum = 0.0
        var count = 0
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            sum += 0.2126 * Double(bytes[offset]) + 0.7152 * Double(bytes[offset + 1]) + 0.0722 * Double(bytes[offset + 2])
            count += 1
        }
        return count > 0 ? sum / Double(count) : 0
    }

    static func runWhisperOnlyTest(arguments: [String]) -> Never {
        guard let index = arguments.firstIndex(of: "--whisper-selftest"), index + 2 < arguments.count else {
            fputs("WHISPER_SELFTEST_FAILED: missing wave/output arguments\n", stderr)
            exit(2)
        }
        let waveURL = URL(fileURLWithPath: arguments[index + 1])
        let outputDirectory = URL(fileURLWithPath: arguments[index + 2], isDirectory: true)
        Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
                let baseURL = outputDirectory.appendingPathComponent("whisper-selftest")
                let result = try await WhisperRunner.transcribe(
                    waveURL: waveURL,
                    outputBaseURL: baseURL,
                    language: "en",
                    progress: { _, _ in }
                )
                let minutes = MinuteGenerator.generate(fromSRT: result.srt, sourceName: waveURL.lastPathComponent)
                let refined = try? await LocalLLMRunner.refineMinutes(extractiveMinutes: minutes, transcript: result.text)
                let finalMinutes = minutes + "\n## 本机模型整理建议\n\n" + (refined ?? "模型未返回")
                try finalMinutes.write(to: outputDirectory.appendingPathComponent("whisper-selftest.纪要.md"), atomically: true, encoding: .utf8)
                let payload: [String: Any] = [
                    "status": "ok",
                    "engine": try WhisperRunner.bundledEngineURL().path,
                    "model": try WhisperRunner.bundledModelURL().path,
                    "srtCharacters": result.srt.count,
                    "transcriptCharacters": result.text.count,
                    "minutesCharacters": minutes.count
                    , "llmCharacters": refined?.count ?? 0
                ]
                print(String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self))
                exit(0)
            } catch {
                fputs("WHISPER_SELFTEST_FAILED: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }

    static func runAITest(arguments: [String]) -> Never {
        guard let index = arguments.firstIndex(of: "--ai-selftest"), index + 2 < arguments.count else {
            fputs("AI_SELFTEST_FAILED: missing input/output arguments\n", stderr)
            exit(2)
        }
        let inputURL = URL(fileURLWithPath: arguments[index + 1])
        let outputDirectory = URL(fileURLWithPath: arguments[index + 2], isDirectory: true)
        Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
                let waveURL = outputDirectory.appendingPathComponent("selftest.wav")
                let baseURL = outputDirectory.appendingPathComponent("selftest")
                try await AudioExtractor.extractPCM16KWave(from: inputURL, to: waveURL)
                let result = try await WhisperRunner.transcribe(
                    waveURL: waveURL,
                    outputBaseURL: baseURL,
                    language: "auto",
                    progress: { _, _ in }
                )
                let minutes = MinuteGenerator.generate(fromSRT: result.srt, sourceName: inputURL.lastPathComponent)
                let payload: [String: Any] = [
                    "status": "ok",
                    "engine": try WhisperRunner.bundledEngineURL().path,
                    "model": try WhisperRunner.bundledModelURL().path,
                    "srtCharacters": result.srt.count,
                    "transcriptCharacters": result.text.count,
                    "minutesCharacters": minutes.count
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                print(String(decoding: data, as: UTF8.self))
                exit(0)
            } catch {
                fputs("AI_SELFTEST_FAILED: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }

    static func run(arguments: [String]) -> Never {
        do {
            let outputDirectory: URL
            if let index = arguments.firstIndex(of: "--self-test"), index + 1 < arguments.count {
                outputDirectory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            } else {
                outputDirectory = FileManager.default.temporaryDirectory
            }
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            let output = outputDirectory.appendingPathComponent("RillRecorder-selftest-\(UUID().uuidString).mov")
            let writer = try AVAssetWriter(outputURL: output, fileType: .mov)

            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 1920,
                AVVideoHeightKey: 1080,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 8_000_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoExpectedSourceFrameRateKey: 30
                ]
            ]
            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            guard writer.canAdd(videoInput) else { throw SelfTestError.videoInputRejected }
            writer.add(videoInput)

            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48_000,
                AVEncoderBitRateKey: 192_000
            ]
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            guard writer.canAdd(audioInput) else { throw SelfTestError.audioInputRejected }
            writer.add(audioInput)

            guard writer.status == .unknown else {
                throw SelfTestError.writerDidNotStart
            }
            let configuration = SCStreamConfiguration()
            configuration.width = 1920
            configuration.height = 1080
            configuration.capturesAudio = true
            configuration.sampleRate = 48_000
            configuration.channelCount = 2
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            guard configuration.width == 1920, configuration.height == 1080, configuration.capturesAudio else {
                throw SelfTestError.captureConfigurationRejected
            }
            #if arch(arm64)
            let runningArchitecture = "arm64"
            #elseif arch(x86_64)
            let runningArchitecture = "x86_64"
            #else
            let runningArchitecture = "unknown"
            #endif
            let payload: [String: Any] = [
                "status": "configuration-ok",
                "runningArchitecture": runningArchitecture,
                "video": "H.264",
                "audio": "AAC 48k stereo",
                "container": "mov",
                "screenCapturePermission": CGPreflightScreenCaptureAccess(),
                "encoderStart": "not-tested-in-headless-self-test"
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            print(String(decoding: data, as: UTF8.self))
            exit(0)
        } catch {
            fputs("SELFTEST_FAILED: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}

enum SelfTestError: LocalizedError {
    case videoInputRejected
    case audioInputRejected
    case writerDidNotStart
    case captureConfigurationRejected
    case mediaSyntheticFailed(String)

    var errorDescription: String? {
        switch self {
        case .videoInputRejected: return "视频编码输入被系统拒绝"
        case .audioInputRejected: return "音频编码输入被系统拒绝"
        case .writerDidNotStart: return "AVAssetWriter 初始状态异常"
        case .captureConfigurationRejected: return "ScreenCaptureKit 配置检查失败"
        case .mediaSyntheticFailed(let detail): return detail
        }
    }
}

private extension Data {
    mutating func append(bytes text: String) {
        append(contentsOf: text.utf8)
    }

    mutating func append<T: FixedWidthInteger>(le value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}
