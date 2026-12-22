import AVFoundation
import CoreMedia
import Foundation

enum AudioExtractionError: LocalizedError {
    case unsupportedMedia
    case readerFailure(String)
    case noAudioData

    var errorDescription: String? {
        switch self {
        case .unsupportedMedia:
            return "所选文件中没有可读取的音轨。"
        case .readerFailure(let detail):
            return "音轨解码失败：\(detail)"
        case .noAudioData:
            return "音轨存在，但没有解出任何音频采样。"
        }
    }
}

enum AudioExtractor {
    static func extractPCM16KWave(from sourceURL: URL, to outputURL: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            try extractSynchronously(from: sourceURL, to: outputURL)
        }.value
    }

    private static func extractSynchronously(from sourceURL: URL, to outputURL: URL) throws {
        let asset = AVURLAsset(url: sourceURL)
        let tracks = asset.tracks(withMediaType: .audio)
        guard !tracks.isEmpty else {
            throw AudioExtractionError.unsupportedMedia
        }
        if tracks.count == 1 {
            try extractSingleTrack(asset: asset, track: tracks[0], outputURL: outputURL)
            return
        }
        try extractMixedTracks(asset: asset, tracks: tracks, outputURL: outputURL)
    }

    private static func pcmSettings() -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }

    private static func extractSingleTrack(asset: AVAsset, track: AVAssetTrack, outputURL: URL) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings())
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AudioExtractionError.readerFailure("系统拒绝了 PCM 输出配置。")
        }
        reader.add(output)
        guard reader.startReading() else {
            let error = reader.error as NSError?
            throw AudioExtractionError.readerFailure(error.map { "\($0.domain) \($0.code)：\($0.localizedDescription) \($0.userInfo)" } ?? "无法启动音轨读取。")
        }

        var pcm = Data()
        var sampleRate: UInt32 = 16_000
        var channelCount: UInt16 = 1
        var bitsPerSample: UInt16 = 16
        var didReadFormat = false

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            if !didReadFormat, let description = CMSampleBufferGetFormatDescription(sampleBuffer),
               let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                sampleRate = UInt32(streamDescription.mSampleRate)
                channelCount = UInt16(streamDescription.mChannelsPerFrame)
                bitsPerSample = UInt16(streamDescription.mBitsPerChannel)
                didReadFormat = true
            }
            pcm.append(try copyPCMData(from: sampleBuffer))
        }

        if reader.status == .failed {
            let error = reader.error as NSError?
            throw AudioExtractionError.readerFailure(error.map { "\($0.domain) \($0.code)：\($0.localizedDescription)" } ?? "读取音轨失败。")
        }
        guard !pcm.isEmpty else { throw AudioExtractionError.noAudioData }
        let header = makeWaveHeader(
            dataBytes: UInt32(clamping: pcm.count),
            sampleRate: sampleRate,
            channelCount: channelCount,
            bitsPerSample: bitsPerSample
        )
        var wave = Data(capacity: header.count + pcm.count)
        wave.append(header)
        wave.append(pcm)
        try wave.write(to: outputURL, options: .atomic)
    }

    /// Mixes the system-audio and microphone tracks from new Mac recordings into one mono PCM track.
    /// Both tracks are encoded by RecordingSink as 48 kHz stereo AAC.
    private static func extractMixedTracks(asset: AVAsset, tracks: [AVAssetTrack], outputURL: URL) throws {
        let starts = tracks.compactMap { track -> Double? in
            let value = CMTimeGetSeconds(track.timeRange.start)
            return value.isFinite ? value : nil
        }
        let baseSeconds = starts.min() ?? 0
        var mixed: [Int32] = []
        var sampleRate: UInt32 = 0

        for track in tracks {
            if Task.isCancelled { throw CancellationError() }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings())
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                throw AudioExtractionError.readerFailure("系统拒绝了 PCM 输出配置。")
            }
            reader.add(output)
            guard reader.startReading() else {
                let error = reader.error as NSError?
                throw AudioExtractionError.readerFailure(error.map { "\($0.domain) \($0.code)：\($0.localizedDescription) \($0.userInfo)" } ?? "无法启动音轨读取。")
            }

            while reader.status == .reading {
                if Task.isCancelled {
                    reader.cancelReading()
                    throw CancellationError()
                }
                guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
                guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
                      let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
                    continue
                }
                let bufferRate = UInt32(streamDescription.mSampleRate)
                let channels = max(1, Int(streamDescription.mChannelsPerFrame))
                if sampleRate == 0 { sampleRate = bufferRate }
                guard bufferRate == sampleRate else {
                    throw AudioExtractionError.readerFailure("多条音轨采样率不一致（\(sampleRate) / \(bufferRate)），无法安全混合。")
                }
                let bytes = try copyPCMData(from: sampleBuffer)
                guard bytes.count >= channels * 2 else { continue }
                let frames = bytes.count / (channels * 2)
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                let startFrame = pts.isFinite ? max(0, Int(((pts - baseSeconds) * Double(sampleRate)).rounded())) : 0
                let required = startFrame + frames
                if mixed.count < required {
                    mixed.append(contentsOf: repeatElement(0, count: required - mixed.count))
                }
                bytes.withUnsafeBytes { raw in
                    for frame in 0..<frames {
                        var sum = 0
                        for channel in 0..<channels {
                            let offset = (frame * channels + channel) * 2
                            let rawSample = UInt16(raw[offset]) | UInt16(raw[offset + 1]) << 8
                            sum += Int(Int16(bitPattern: rawSample))
                        }
                        mixed[startFrame + frame] += Int32(sum / channels)
                    }
                }
            }

            if reader.status == .failed {
                let error = reader.error as NSError?
                throw AudioExtractionError.readerFailure(error.map { "\($0.domain) \($0.code)：\($0.localizedDescription)" } ?? "读取音轨失败。")
            }
        }

        guard !mixed.isEmpty else { throw AudioExtractionError.noAudioData }
        var pcm = Data(capacity: mixed.count * 2)
        pcm.reserveCapacity(mixed.count * 2)
        for sum in mixed {
            let clamped = Int16(clamping: max(Int32(Int16.min), min(Int32(Int16.max), sum)))
            let bitPattern = UInt16(bitPattern: clamped)
            pcm.append(UInt8(truncatingIfNeeded: bitPattern))
            pcm.append(UInt8(bitPattern >> 8))
        }
        let dataBytes = UInt32(clamping: pcm.count)
        let header = makeWaveHeader(dataBytes: dataBytes, sampleRate: sampleRate, channelCount: 1, bitsPerSample: 16)
        var wave = Data(capacity: header.count + pcm.count)
        wave.append(header)
        wave.append(pcm)
        try wave.write(to: outputURL, options: .atomic)
    }

    private static func copyPCMData(from sampleBuffer: CMSampleBuffer) throws -> Data {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return Data() }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return Data() }
        var bytes = Data(count: length)
        let status = bytes.withUnsafeMutableBytes { rawBuffer -> OSStatus in
            guard let base = rawBuffer.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        guard status == kCMBlockBufferNoErr else {
            throw AudioExtractionError.readerFailure("音频块复制失败，状态码 \(status)。")
        }
        return bytes
    }

    private static func makeWaveHeader(dataBytes: UInt32, sampleRate: UInt32, channelCount: UInt16, bitsPerSample: UInt16) -> Data {
        let blockAlign = channelCount * bitsPerSample / 8
        let byteRate = sampleRate * UInt32(blockAlign)
        var data = Data()
        data.appendASCII("RIFF")
        data.appendLE(UInt32(36) &+ dataBytes)
        data.appendASCII("WAVE")
        data.appendASCII("fmt ")
        data.appendLE(UInt32(16))
        data.appendLE(UInt16(1))
        data.appendLE(channelCount)
        data.appendLE(sampleRate)
        data.appendLE(byteRate)
        data.appendLE(blockAlign)
        data.appendLE(bitsPerSample)
        data.appendASCII("data")
        data.appendLE(dataBytes)
        return data
    }
}

private extension Data {
    mutating func appendASCII(_ string: String) {
        append(contentsOf: string.utf8)
    }

    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}
