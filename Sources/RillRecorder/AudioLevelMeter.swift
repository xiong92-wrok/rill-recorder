import AVFoundation
import CoreMedia
import Foundation

enum AudioTrackKind: String, CaseIterable, Sendable {
    case system
    case microphone

    var title: String {
        switch self {
        case .system: return "系统声音"
        case .microphone: return "麦克风"
        }
    }
}

struct AudioLevelReading: Equatable, Sendable {
    var peak: Float = 0
    var isClipping = false
    var isNearClipping = false
    var silenceDuration: TimeInterval = 0
    var isNoSignal = false
    var isMuted = false
    var isEnabled = false

    static let zero = AudioLevelReading()

    var decibels: Float {
        guard peak > 0 else { return -.infinity }
        return 20 * log10(max(peak, 0.000_001))
    }
}

struct AudioLevelSnapshot: Equatable, Sendable {
    var system = AudioLevelReading.zero
    var microphone = AudioLevelReading.zero
    var isPaused = false

    static let zero = AudioLevelSnapshot()

    func reading(for kind: AudioTrackKind) -> AudioLevelReading {
        switch kind {
        case .system: return system
        case .microphone: return microphone
        }
    }
}

struct AudioLevelStateMachine: Sendable {
    static let clippingThreshold: Float = 0.99
    static let nearClippingThreshold: Float = 0.89
    static let silenceThreshold: Float = 0.000_5
    static let noSignalAfter: TimeInterval = 5
    static let warningHold: TimeInterval = 1.2
    static let peakDecayAfter: TimeInterval = 0.35

    private struct TrackState: Sendable {
        var enabled = false
        var muted = false
        var peak: Float = 0
        var lastSampleAt: Date?
        var silenceStartedAt: Date?
        var clipUntil: Date?
        var nearClipUntil: Date?
    }

    private var system = TrackState()
    private var microphone = TrackState()
    private var paused = false
    private var pausedAt: Date?

    var isPaused: Bool { paused }

    mutating func start(systemEnabled: Bool, microphoneEnabled: Bool, at date: Date) {
        system = TrackState(enabled: systemEnabled, silenceStartedAt: systemEnabled ? date : nil)
        microphone = TrackState(enabled: microphoneEnabled, silenceStartedAt: microphoneEnabled ? date : nil)
        paused = false
        pausedAt = nil
    }

    mutating func stop() {
        system = TrackState()
        microphone = TrackState()
        paused = false
        pausedAt = nil
    }

    mutating func pause(at date: Date) {
        guard !paused else { return }
        paused = true
        pausedAt = date
    }

    mutating func resume(at date: Date) {
        guard paused else { return }
        let pauseDuration = max(0, date.timeIntervalSince(pausedAt ?? date))
        Self.shiftTimes(in: &system, by: pauseDuration, date: date)
        Self.shiftTimes(in: &microphone, by: pauseDuration, date: date)
        paused = false
        pausedAt = nil
    }

    mutating func setMuted(_ kind: AudioTrackKind, muted: Bool, at date: Date) {
        let stateDate = paused ? (pausedAt ?? date) : date
        updateTrack(kind) { track in
            guard track.muted != muted else { return }
            track.muted = muted
            track.peak = 0
            track.lastSampleAt = nil
            track.clipUntil = nil
            track.nearClipUntil = nil
            track.silenceStartedAt = (track.enabled && !muted) ? stateDate : nil
        }
    }

    mutating func record(_ kind: AudioTrackKind, peak rawPeak: Float, at date: Date) {
        guard !paused else { return }
        updateTrack(kind) { track in
            guard track.enabled, !track.muted else {
                track.peak = 0
                track.silenceStartedAt = nil
                return
            }
            let peak = AudioPeakAnalyzer.clamp(rawPeak)
            track.peak = peak
            track.lastSampleAt = date
            if peak >= Self.clippingThreshold {
                track.clipUntil = date.addingTimeInterval(Self.warningHold)
                track.nearClipUntil = date.addingTimeInterval(Self.warningHold)
                track.silenceStartedAt = nil
            } else if peak >= Self.nearClippingThreshold {
                track.nearClipUntil = date.addingTimeInterval(Self.warningHold)
                track.silenceStartedAt = nil
            } else if peak < Self.silenceThreshold {
                if track.silenceStartedAt == nil { track.silenceStartedAt = date }
            } else {
                track.silenceStartedAt = nil
            }
        }
    }

    mutating func tick(at date: Date) {
        guard !paused else { return }
        decayIfStale(&system, at: date)
        decayIfStale(&microphone, at: date)
    }

    func snapshot(at date: Date) -> AudioLevelSnapshot {
        let effectiveDate = paused ? (pausedAt ?? date) : date
        return AudioLevelSnapshot(
            system: reading(from: system, at: effectiveDate),
            microphone: reading(from: microphone, at: effectiveDate),
            isPaused: paused
        )
    }

    private func reading(from track: TrackState, at date: Date) -> AudioLevelReading {
        guard track.enabled else { return .zero }
        if track.muted {
            return AudioLevelReading(peak: 0, isMuted: true, isEnabled: true)
        }
        let silenceDuration = max(0, date.timeIntervalSince(track.silenceStartedAt ?? date))
        return AudioLevelReading(
            peak: track.peak,
            isClipping: (track.clipUntil ?? .distantPast) > date,
            isNearClipping: (track.nearClipUntil ?? .distantPast) > date,
            silenceDuration: silenceDuration,
            isNoSignal: silenceDuration >= Self.noSignalAfter,
            isMuted: false,
            isEnabled: true
        )
    }

    private static func shiftTimes(in track: inout TrackState, by pauseDuration: TimeInterval, date: Date) {
        guard track.enabled, !track.muted else { return }
        if let silenceStartedAt = track.silenceStartedAt {
            track.silenceStartedAt = silenceStartedAt.addingTimeInterval(pauseDuration)
        }
        if let clipUntil = track.clipUntil {
            track.clipUntil = clipUntil.addingTimeInterval(pauseDuration)
        }
        if let nearClipUntil = track.nearClipUntil {
            track.nearClipUntil = nearClipUntil.addingTimeInterval(pauseDuration)
        }
        if track.lastSampleAt != nil { track.lastSampleAt = date }
    }

    private mutating func updateTrack(_ kind: AudioTrackKind, _ update: (inout TrackState) -> Void) {
        switch kind {
        case .system: update(&system)
        case .microphone: update(&microphone)
        }
    }

    private func decayIfStale(_ track: inout TrackState, at date: Date) {
        guard track.enabled, !track.muted, let lastSampleAt = track.lastSampleAt else { return }
        if date.timeIntervalSince(lastSampleAt) > Self.peakDecayAfter {
            track.peak = 0
            track.lastSampleAt = nil
        }
    }
}

struct AudioPCMFrameMetrics: Equatable, Sendable {
    var peak: Float
    var rootMeanSquare: Float
    var sampleCount: Int
}

enum AudioPeakAnalyzer {
    private struct Accumulator {
        var peak: Float = 0
        var sumSquares = 0.0
        var sampleCount = 0

        mutating func add(_ value: Double) {
            guard !value.isNaN else { return }
            let magnitude = abs(value)
            let normalized = magnitude.isFinite ? magnitude : 1
            peak = max(peak, Float(min(1, normalized)))
            let squaredValue = min(1, normalized)
            sumSquares += squaredValue * squaredValue
            sampleCount += 1
        }

        var metrics: AudioPCMFrameMetrics {
            let rms = sampleCount > 0 ? Float(sqrt(sumSquares / Double(sampleCount))) : 0
            return AudioPCMFrameMetrics(peak: peak, rootMeanSquare: rms, sampleCount: sampleCount)
        }
    }

    static func clamp(_ peak: Float) -> Float {
        guard !peak.isNaN else { return 0 }
        return min(1, max(0, peak.isFinite ? peak : 1))
    }

    static func peak(in sampleBuffer: CMSampleBuffer) -> Float {
        metrics(in: sampleBuffer).peak
    }

    static func metrics(in sampleBuffer: CMSampleBuffer) -> AudioPCMFrameMetrics {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let streamPointer = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
            return AudioPCMFrameMetrics(peak: 0, rootMeanSquare: 0, sampleCount: 0)
        }
        let stream = streamPointer.pointee
        guard stream.mFormatID == kAudioFormatLinearPCM else {
            return AudioPCMFrameMetrics(peak: 0, rootMeanSquare: 0, sampleCount: 0)
        }

        var neededSize = 0
        var status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: nil
        )
        guard status == noErr, neededSize > 0 else {
            return AudioPCMFrameMetrics(peak: 0, rootMeanSquare: 0, sampleCount: 0)
        }

        let rawList = UnsafeMutableRawPointer.allocate(
            byteCount: neededSize,
            alignment: max(MemoryLayout<AudioBufferList>.alignment, 16)
        )
        defer { rawList.deallocate() }
        let bufferList = rawList.assumingMemoryBound(to: AudioBufferList.self)
        var retainedBlockBuffer: CMBlockBuffer?
        status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: bufferList,
            bufferListSize: neededSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &retainedBlockBuffer
        )
        guard status == noErr else {
            return AudioPCMFrameMetrics(peak: 0, rootMeanSquare: 0, sampleCount: 0)
        }
        _ = retainedBlockBuffer

        let isFloat = stream.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isBigEndian = stream.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        let bits = Int(stream.mBitsPerChannel)
        let bytesPerSample = max(1, bits / 8)
        var accumulator = Accumulator()
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)

        for audioBuffer in buffers {
            guard let data = audioBuffer.mData else { continue }
            let sampleCount = Int(audioBuffer.mDataByteSize) / bytesPerSample
            guard sampleCount > 0 else { continue }
            accumulate(
                data: data,
                sampleCount: sampleCount,
                bits: bits,
                isFloat: isFloat,
                isBigEndian: isBigEndian,
                into: &accumulator
            )
        }
        return accumulator.metrics
    }

    static func peak(floatSamples: [Float]) -> Float {
        var accumulator = Accumulator()
        for sample in floatSamples { accumulator.add(Double(sample)) }
        return accumulator.metrics.peak
    }

    static func peak(int16Samples: [Int16]) -> Float {
        var accumulator = Accumulator()
        for sample in int16Samples { accumulator.add(Double(sample) / 32_768.0) }
        return accumulator.metrics.peak
    }

    private static func accumulate(
        data: UnsafeMutableRawPointer,
        sampleCount: Int,
        bits: Int,
        isFloat: Bool,
        isBigEndian: Bool,
        into accumulator: inout Accumulator
    ) {
        if isFloat && bits == 32 {
            let values = data.assumingMemoryBound(to: UInt32.self)
            for index in 0..<sampleCount {
                let bitsValue = isBigEndian ? UInt32(bigEndian: values[index]) : values[index]
                accumulator.add(Double(Float(bitPattern: bitsValue)))
            }
            return
        }
        if isFloat && bits == 64 {
            let values = data.assumingMemoryBound(to: UInt64.self)
            for index in 0..<sampleCount {
                let bitsValue = isBigEndian ? UInt64(bigEndian: values[index]) : values[index]
                accumulator.add(Double(bitPattern: bitsValue))
            }
            return
        }
        if !isFloat && bits == 16 {
            let values = data.assumingMemoryBound(to: UInt16.self)
            for index in 0..<sampleCount {
                let bitsValue = isBigEndian ? UInt16(bigEndian: values[index]) : values[index]
                accumulator.add(Double(Int16(bitPattern: bitsValue)) / 32_768.0)
            }
            return
        }
        if !isFloat && bits == 32 {
            let values = data.assumingMemoryBound(to: UInt32.self)
            for index in 0..<sampleCount {
                let bitsValue = isBigEndian ? UInt32(bigEndian: values[index]) : values[index]
                accumulator.add(Double(Int32(bitPattern: bitsValue)) / 2_147_483_648.0)
            }
            return
        }
        if !isFloat && bits == 8 {
            let values = data.assumingMemoryBound(to: UInt8.self)
            for index in 0..<sampleCount {
                accumulator.add(Double(Int8(bitPattern: values[index])) / 128.0)
            }
            return
        }
        if !isFloat && bits == 24 {
            for index in 0..<sampleCount {
                let offset = index * 3
                let first = UInt32(data.load(fromByteOffset: offset, as: UInt8.self))
                let second = UInt32(data.load(fromByteOffset: offset + 1, as: UInt8.self))
                let third = UInt32(data.load(fromByteOffset: offset + 2, as: UInt8.self))
                let unsigned = isBigEndian
                    ? ((first << 16) | (second << 8) | third)
                    : ((third << 16) | (second << 8) | first)
                let signed = Int32(bitPattern: unsigned << 8) >> 8
                accumulator.add(Double(signed) / 8_388_608.0)
            }
        }
    }
}

enum AudioSilenceFactory {
    static func makeSilentCopy(of sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let sourceBlock = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }
        let length = CMBlockBufferGetDataLength(sourceBlock)
        guard length > 0 else { return nil }

        var silentBlock: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &silentBlock
        )
        guard status == kCMBlockBufferNoErr, let silentBlock else { return nil }
        guard CMBlockBufferAssureBlockMemory(silentBlock) == kCMBlockBufferNoErr else { return nil }

        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        status = CMBlockBufferGetDataPointer(
            silentBlock,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let dataPointer, totalLength > 0 else { return nil }
        memset(dataPointer, 0, totalLength)

        var timingCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &timingCount)
        var timings = [CMSampleTimingInfo]()
        if timingCount > 0 {
            timings = [CMSampleTimingInfo](
                repeating: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid),
                count: timingCount
            )
            CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: timingCount, arrayToFill: &timings, entriesNeededOut: &timingCount)
        }

        var copiedBuffer: CMSampleBuffer?
        status = timings.withUnsafeMutableBufferPointer { timingBuffer in
            CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: silentBlock,
                formatDescription: formatDescription,
                sampleCount: CMSampleBufferGetNumSamples(sampleBuffer),
                sampleTimingEntryCount: timingCount,
                sampleTimingArray: timingBuffer.baseAddress,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &copiedBuffer
            )
        }
        guard status == noErr else { return nil }
        return copiedBuffer
    }
}
