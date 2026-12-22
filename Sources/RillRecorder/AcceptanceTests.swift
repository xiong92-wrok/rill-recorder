import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import QuartzCore

enum AcceptanceTests {
    @MainActor
    static func runAudioLevelTest(arguments: [String]) -> Never {
        Task { @MainActor in
            do {
                let directory = outputDirectory(from: arguments, after: "--audio-level-selftest")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let result = try syntheticAudioLevelResult()
                var payload = result.payload
                payload["status"] = result.passed ? "ok" : "failed"
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
                try data.write(to: directory.appendingPathComponent("audio-level-selftest-result.json"), options: .atomic)
                print(String(decoding: data, as: UTF8.self))
                exit(result.passed ? 0 : 1)
            } catch {
                fputs("AUDIO_LEVEL_SELFTEST_FAILED: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }

    private static func syntheticAudioLevelResult() throws -> (passed: Bool, payload: [String: Any]) {
        let floatPeak = AudioPeakAnalyzer.peak(floatSamples: [-0.25, 0.5, -0.75, 0])
        let clampedPeak = AudioPeakAnalyzer.peak(floatSamples: [0.25, 1.5, -0.5])
        let int16Peak = AudioPeakAnalyzer.peak(int16Samples: [0, -16_384, 16_384])
        let sampleBuffer = try makeFloat32SampleBuffer(samples: [-0.125, 0.625, -0.5, 0.25])
        let parsedMetrics = AudioPeakAnalyzer.metrics(in: sampleBuffer)
        let silentCopy = AudioSilenceFactory.makeSilentCopy(of: sampleBuffer)
        let silentMetrics = silentCopy.map { AudioPeakAnalyzer.metrics(in: $0) }
            ?? AudioPCMFrameMetrics(peak: 1, rootMeanSquare: 1, sampleCount: 0)
        let silentTimingMatches = silentCopy.map {
            CMSampleBufferGetPresentationTimeStamp($0) == CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        } ?? false
        let pcmPassed = abs(floatPeak - 0.75) < 0.0001
            && abs(clampedPeak - 1) < 0.0001
            && abs(int16Peak - 0.5) < 0.0001
            && abs(parsedMetrics.peak - 0.625) < 0.0001
            && parsedMetrics.sampleCount == 4
            && silentMetrics.peak == 0
            && silentMetrics.sampleCount == 4
            && silentTimingMatches

        let base = Date(timeIntervalSince1970: 1_000)
        var isolation = AudioLevelStateMachine()
        isolation.start(systemEnabled: true, microphoneEnabled: true, at: base)
        isolation.record(.system, peak: 0.25, at: base.addingTimeInterval(0.01))
        let onlySystem = isolation.snapshot(at: base.addingTimeInterval(0.01))
        isolation.record(.system, peak: 0, at: base.addingTimeInterval(0.02))
        isolation.record(.microphone, peak: 0.625, at: base.addingTimeInterval(0.02))
        let onlyMicrophone = isolation.snapshot(at: base.addingTimeInterval(0.02))
        let isolationPassed = abs(onlySystem.system.peak - 0.25) < 0.0001
            && onlySystem.microphone.peak == 0
            && onlyMicrophone.system.peak == 0
            && abs(onlyMicrophone.microphone.peak - 0.625) < 0.0001

        var warnings = AudioLevelStateMachine()
        warnings.start(systemEnabled: true, microphoneEnabled: true, at: base)
        warnings.record(.system, peak: 0.9, at: base.addingTimeInterval(0.01))
        warnings.record(.microphone, peak: 0.995, at: base.addingTimeInterval(0.01))
        let warningSnapshot = warnings.snapshot(at: base.addingTimeInterval(0.02))
        warnings.tick(at: base.addingTimeInterval(1.3))
        let warningExpired = warnings.snapshot(at: base.addingTimeInterval(1.3))
        let warningsPassed = warningSnapshot.system.isNearClipping
            && !warningSnapshot.system.isClipping
            && warningSnapshot.microphone.isNearClipping
            && warningSnapshot.microphone.isClipping
            && !warningExpired.system.isNearClipping
            && !warningExpired.microphone.isClipping

        var silence = AudioLevelStateMachine()
        silence.start(systemEnabled: true, microphoneEnabled: true, at: base)
        silence.tick(at: base.addingTimeInterval(4.9))
        let beforeNoSignal = silence.snapshot(at: base.addingTimeInterval(4.9))
        silence.tick(at: base.addingTimeInterval(5.1))
        let afterNoSignal = silence.snapshot(at: base.addingTimeInterval(5.1))
        let noSignalPassed = !beforeNoSignal.system.isNoSignal
            && afterNoSignal.system.isNoSignal
            && afterNoSignal.microphone.isNoSignal

        var pause = AudioLevelStateMachine()
        pause.start(systemEnabled: true, microphoneEnabled: false, at: base)
        pause.record(.system, peak: 0.42, at: base.addingTimeInterval(0.1))
        pause.pause(at: base.addingTimeInterval(0.2))
        let frozen = pause.snapshot(at: base.addingTimeInterval(0.2))
        pause.tick(at: base.addingTimeInterval(10))
        let frozenLater = pause.snapshot(at: base.addingTimeInterval(10))
        pause.resume(at: base.addingTimeInterval(10))
        let resumed = pause.snapshot(at: base.addingTimeInterval(10))
        pause.record(.system, peak: 0.18, at: base.addingTimeInterval(10.1))
        let afterResumeSample = pause.snapshot(at: base.addingTimeInterval(10.1))
        pause.stop()
        let stopped = pause.snapshot(at: base.addingTimeInterval(10.1))
        let pausePassed = frozen == frozenLater
            && !resumed.isPaused
            && resumed.system == frozen.system
            && abs(afterResumeSample.system.peak - 0.18) < 0.0001
            && stopped == .zero

        var muted = AudioLevelStateMachine()
        muted.start(systemEnabled: true, microphoneEnabled: true, at: base)
        muted.record(.system, peak: 0.4, at: base.addingTimeInterval(0.01))
        muted.record(.microphone, peak: 0.3, at: base.addingTimeInterval(0.01))
        muted.setMuted(.system, muted: true, at: base.addingTimeInterval(0.05))
        let muteSnapshot = muted.snapshot(at: base.addingTimeInterval(0.05))
        muted.setMuted(.system, muted: false, at: base.addingTimeInterval(0.1))
        muted.tick(at: base.addingTimeInterval(4.0))
        let shortlyAfterUnmute = muted.snapshot(at: base.addingTimeInterval(4.0))
        muted.tick(at: base.addingTimeInterval(5.2))
        let longAfterUnmute = muted.snapshot(at: base.addingTimeInterval(5.2))
        var pausedMute = AudioLevelStateMachine()
        pausedMute.start(systemEnabled: true, microphoneEnabled: false, at: base)
        pausedMute.pause(at: base.addingTimeInterval(0.2))
        pausedMute.setMuted(.system, muted: true, at: base.addingTimeInterval(1.0))
        pausedMute.setMuted(.system, muted: false, at: base.addingTimeInterval(2.0))
        pausedMute.resume(at: base.addingTimeInterval(10.0))
        pausedMute.tick(at: base.addingTimeInterval(14.9))
        let pausedMuteBeforeFiveSeconds = pausedMute.snapshot(at: base.addingTimeInterval(14.9))
        pausedMute.tick(at: base.addingTimeInterval(15.1))
        let pausedMuteAfterFiveSeconds = pausedMute.snapshot(at: base.addingTimeInterval(15.1))
        let pausedMutePassed = !pausedMuteBeforeFiveSeconds.system.isNoSignal
            && pausedMuteAfterFiveSeconds.system.isNoSignal
        let mutePassed = muteSnapshot.system.isMuted
            && muteSnapshot.system.peak == 0
            && !muteSnapshot.system.isNoSignal
            && abs(muteSnapshot.microphone.peak - 0.3) < 0.0001
            && !shortlyAfterUnmute.system.isNoSignal
            && longAfterUnmute.system.isNoSignal
            && pausedMutePassed

        let passed = pcmPassed && isolationPassed && warningsPassed && noSignalPassed && pausePassed && mutePassed
        let payload: [String: Any] = [
            "pcm": [
                "floatKnownPeak": floatPeak,
                "floatClampedPeak": clampedPeak,
                "int16KnownPeak": int16Peak,
                "sampleBufferPeak": parsedMetrics.peak,
                "sampleBufferRMS": parsedMetrics.rootMeanSquare,
                "sampleBufferSampleCount": parsedMetrics.sampleCount,
                "silentCopyPeak": silentMetrics.peak,
                "silentCopyTimingMatches": silentTimingMatches,
                "passed": pcmPassed
            ],
            "dualSourceIsolation": [
                "systemPeak": onlySystem.system.peak,
                "microphonePeakAfterSwitch": onlyMicrophone.microphone.peak,
                "passed": isolationPassed
            ],
            "warnings": [
                "systemNearClipping": warningSnapshot.system.isNearClipping,
                "systemClipping": warningSnapshot.system.isClipping,
                "microphoneNearClipping": warningSnapshot.microphone.isNearClipping,
                "microphoneClipping": warningSnapshot.microphone.isClipping,
                "holdReleased": !warningExpired.microphone.isClipping,
                "passed": warningsPassed
            ],
            "noSignal": [
                "beforeFiveSeconds": beforeNoSignal.system.isNoSignal,
                "afterFiveSeconds": afterNoSignal.system.isNoSignal,
                "microphoneAfterFiveSeconds": afterNoSignal.microphone.isNoSignal,
                "passed": noSignalPassed
            ],
            "pauseResumeStop": [
                "frozenAcrossTick": frozen == frozenLater,
                "sameReadingOnResume": resumed.system == frozen.system,
                "newSamplePeak": afterResumeSample.system.peak,
                "stoppedAtZero": stopped == .zero,
                "passed": pausePassed
            ],
            "mute": [
                "systemMuted": muteSnapshot.system.isMuted,
                "systemPeak": muteSnapshot.system.peak,
                "microphoneUnaffected": muteSnapshot.microphone.peak,
                "noSignalTimerRestarted": !shortlyAfterUnmute.system.isNoSignal && longAfterUnmute.system.isNoSignal,
                "pauseAwareUnmuteTimer": pausedMutePassed,
                "passed": mutePassed
            ]
        ]
        return (passed, payload)
    }

    private static func makeFloat32SampleBuffer(samples: [Float], sampleRate: Double = 48_000, channels: UInt32 = 2) throws -> CMSampleBuffer {
        guard !samples.isEmpty, samples.count % Int(channels) == 0 else {
            throw AcceptanceTestError.failed("合成 PCM 样本数不能整除声道数")
        }
        var stream = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDescription: CMAudioFormatDescription?
        var status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &stream,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDescription
        )
        guard status == noErr, let formatDescription else {
            throw AcceptanceTestError.failed("无法创建合成 PCM 格式描述")
        }

        let bytes = samples.withUnsafeBytes { Data($0) }
        var blockBuffer: CMBlockBuffer?
        status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: bytes.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else {
            throw AcceptanceTestError.failed("无法分配合成 PCM 数据块")
        }
        status = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: bytes.count
            )
        }
        guard status == kCMBlockBufferNoErr else {
            throw AcceptanceTestError.failed("无法写入合成 PCM 数据块")
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: samples.count / Int(channels),
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw AcceptanceTestError.failed("无法创建合成 PCM CMSampleBuffer")
        }
        return sampleBuffer
    }

    @MainActor
    static func runCameraPiPSelfTest(arguments: [String]) -> Never {
        let directory = outputDirectory(from: arguments, after: "--camera-pip-selftest")
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let controller = CameraPiPController.shared
                controller.presentForSelfTest()
                guard let screen = NSScreen.main ?? NSScreen.screens.first, let frame = controller.presentedWindowFrame else {
                    throw AcceptanceTestError.failed("画中画窗口未建立")
                }
                let visible = controller.presentedWindowVisible
                let contained = screen.visibleFrame.contains(frame)
                let correctSize = abs(frame.width - 240) < 0.5 && abs(frame.height - 180) < 0.5
                let docked = abs(frame.maxX - (screen.visibleFrame.maxX - 28)) < 1 && abs(frame.minY - (screen.visibleFrame.minY + 28)) < 1
                let statusShown = !controller.statusMessage.isEmpty
                controller.end()
                let closed = !controller.isPresented && !controller.presentedWindowVisible && controller.presentedWindowFrame == nil
                let passed = visible && contained && correctSize && docked && statusShown && closed
                let payload: [String: Any] = [
                    "status": passed ? "ok" : "failed",
                    "windowVisible": visible,
                    "frameInsideVisibleScreen": contained,
                    "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height],
                    "screenVisibleFrame": ["x": screen.visibleFrame.minX, "y": screen.visibleFrame.minY, "width": screen.visibleFrame.width, "height": screen.visibleFrame.height],
                    "size240x180": correctSize,
                    "dockedBottomRight": docked,
                    "statusTextShown": statusShown,
                    "closedCleanly": closed
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
                try data.write(to: directory.appendingPathComponent("camera-pip-selftest-result.json"), options: .atomic)
                print(String(decoding: data, as: UTF8.self))
                exit(passed ? 0 : 1)
            } catch {
                CameraPiPController.shared.end()
                fputs("CAMERA_PIP_SELFTEST_FAILED: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }

    @MainActor
    static func runAnnotationTest(arguments: [String]) -> Never {
        let directory = outputDirectory(from: arguments, after: "--annotation-selftest")
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let view = AnnotationCanvasView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
                view.addSelfTestStroke()
                view.layoutSubtreeIfNeeded()
                view.display()
                guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                    throw AcceptanceTestError.failed("无法创建标注位图")
                }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let imageURL = directory.appendingPathComponent("annotation-selftest.png")
                guard let png = bitmap.representation(using: .png, properties: [:]) else {
                    throw AcceptanceTestError.failed("无法编码标注位图")
                }
                try png.write(to: imageURL, options: .atomic)
                guard let image = bitmap.cgImage else { throw AcceptanceTestError.failed("标注位图缺少 CGImage") }
                let color = pointRGB(image, x: Int(Double(image.width) * 0.5), y: Int(Double(image.height) * 0.55))
                let strokeRendered = color.red > 0.55 && color.green < 0.45 && color.blue < 0.45
                let undoPassed = view.undoLastStroke() && view.strokes.isEmpty
                let redoPassed = view.redoLastStroke() && view.strokes.count == 1
                let palettesPassed = AnnotationPalette.allCases.count == 4
                ScreenAnnotationController.shared.begin()
                let overlayPresented = ScreenAnnotationController.shared.isPresented && ScreenAnnotationController.shared.currentCanvas?.window?.isVisible == true
                ScreenAnnotationController.shared.end()
                let closed = !ScreenAnnotationController.shared.isPresented && ScreenAnnotationController.shared.currentCanvas == nil
                let passed = strokeRendered && undoPassed && redoPassed && palettesPassed && overlayPresented && closed
                let payload: [String: Any] = [
                    "status": passed ? "ok" : "failed",
                    "strokeRendered": strokeRendered,
                    "undoPassed": undoPassed,
                    "redoPassed": redoPassed,
                    "paletteCount": AnnotationPalette.allCases.count,
                    "sampleRGB": color.dictionary,
                    "overlayPresented": overlayPresented,
                    "overlayClosedByController": closed,
                    "snapshot": imageURL.lastPathComponent
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
                try data.write(to: directory.appendingPathComponent("annotation-selftest-result.json"), options: .atomic)
                print(String(decoding: data, as: UTF8.self))
                exit(passed ? 0 : 1)
            } catch {
                ScreenAnnotationController.shared.end()
                fputs("ANNOTATION_SELFTEST_FAILED: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }

    static func runHotKeyTest(arguments: [String]) -> Never {
        Task { @MainActor in
            do {
                let directory = outputDirectory(from: arguments, after: "--hotkey-selftest")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var recordingCount = 0
                var pauseCount = 0
                var bookmarkCount = 0
                GlobalHotKeyManager.shared.install(
                    toggleRecording: { recordingCount += 1 },
                    togglePause: { pauseCount += 1 },
                    addBookmark: { bookmarkCount += 1 }
                )
                let statuses = GlobalHotKeyManager.shared.registrationStatuses
                let registrationPassed = statuses[AppShortcut.toggleRecording.id] == noErr && statuses[AppShortcut.togglePause.id] == noErr && statuses[AppShortcut.addBookmark.id] == noErr
                let canPostSyntheticEvents = CGPreflightPostEventAccess()
                var carbonDispatchPassed = false

                if canPostSyntheticEvents {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    post(keyCode: CGKeyCode(kVK_ANSI_R), flags: [.maskControl, .maskAlternate])
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    post(keyCode: CGKeyCode(kVK_ANSI_P), flags: [.maskControl, .maskAlternate])
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    post(keyCode: CGKeyCode(kVK_ANSI_B), flags: [.maskControl, .maskAlternate])
                    try? await Task.sleep(nanoseconds: 350_000_000)
                } else {
                    let recordingStatus = sendCarbonEvent(to: .toggleRecording)
                    let pauseStatus = sendCarbonEvent(to: .togglePause)
                    let bookmarkStatus = sendCarbonEvent(to: .addBookmark)
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    carbonDispatchPassed = recordingStatus == noErr && pauseStatus == noErr && bookmarkStatus == noErr
                }

                GlobalHotKeyManager.shared.uninstall()
                let callbacksPassed = recordingCount == 1 && pauseCount == 1 && bookmarkCount == 1
                let passed = registrationPassed && callbacksPassed && (canPostSyntheticEvents || carbonDispatchPassed)
                let payload: [String: Any] = [
                    "status": passed ? "ok" : "failed",
                    "recordingShortcut": AppShortcut.toggleRecording.displayName,
                    "pauseShortcut": AppShortcut.togglePause.displayName,
                    "bookmarkShortcut": AppShortcut.addBookmark.displayName,
                    "registrationPassed": registrationPassed,
                    "recordingRegistrationStatus": statuses[AppShortcut.toggleRecording.id] ?? -1,
                    "pauseRegistrationStatus": statuses[AppShortcut.togglePause.id] ?? -1,
                    "bookmarkRegistrationStatus": statuses[AppShortcut.addBookmark.id] ?? -1,
                    "syntheticEventPostAccess": canPostSyntheticEvents,
                    "carbonHotkeyEventDispatchPassed": carbonDispatchPassed,
                    "verificationMode": canPostSyntheticEvents ? "synthetic-hid-key-events" : "registered-hotkey-handler-dispatch",
                    "recordingCallbacks": recordingCount,
                    "pauseCallbacks": pauseCount
                    ,"bookmarkCallbacks": bookmarkCount
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
                try data.write(to: directory.appendingPathComponent("hotkey-selftest-result.json"), options: .atomic)
                print(String(decoding: data, as: UTF8.self))
                exit(passed ? 0 : 1)
            } catch {
                GlobalHotKeyManager.shared.uninstall()
                fputs("HOTKEY_SELFTEST_FAILED: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }

    @MainActor
    static func runCaptureTest(arguments: [String]) -> Never {
        let directory = outputDirectory(from: arguments, after: "--capture-selftest")
        let application = NSApplication.shared
        // The capture acceptance test records both a desktop-independent window
        // and the real display composite. A regular foreground application and a
        // window moved onto the active Space make the region sample deterministic.
        application.setActivationPolicy(.regular)
        Task { @MainActor in
            var testWindow: NSWindow?
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let syntheticAudio = try syntheticAudioLevelResult()
                let mainDisplayID = CGMainDisplayID()
                guard let screen = NSScreen.screens.first(where: { candidate in
                    let number = candidate.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                    return number?.uint32Value == mainDisplayID
                }) ?? NSScreen.main ?? NSScreen.screens.first else {
                    throw AcceptanceTestError.failed("没有可用显示器")
                }
                let windowFrame = NSRect(
                    x: screen.frame.minX + 140,
                    y: screen.frame.minY + 140,
                    width: 640,
                    height: 420
                )
                let window = NSWindow(contentRect: windowFrame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.title = "Rill Capture Acceptance"
                window.contentView = CaptureTestView(frame: NSRect(origin: .zero, size: windowFrame.size))
                window.level = .screenSaver
                window.hidesOnDeactivate = false
                window.ignoresMouseEvents = true
                window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
                await presentCaptureTestWindow(window)
                testWindow = window

                let controller = CaptureController(automaticallyRefreshesLibrary: false)
                controller.outputDirectory = directory
                controller.fps = 30
                controller.resolution = .native
                controller.capturesSystemAudio = false
                controller.capturesMicrophone = false

                controller.sourceKind = .window
                controller.selectedWindowID = CGWindowID(window.windowNumber)
                let windowResult = try await record(controller: controller, seconds: 2.2)
                let windowValidation = try validateVideo(at: windowResult, framebufferName: "window-selftest-frame.jpg")

                let region = CGRect(
                    x: window.frame.minX - screen.frame.minX,
                    y: screen.frame.maxY - window.frame.maxY,
                    width: window.frame.width,
                    height: window.frame.height
                )
                controller.sourceKind = .region
                controller.regionX = Int(region.origin.x.rounded())
                controller.regionY = Int(region.origin.y.rounded())
                controller.regionWidth = Int(region.width.rounded())
                controller.regionHeight = Int(region.height.rounded())
                await presentCaptureTestWindow(window, activateApplication: false)
                let regionURL = try await record(controller: controller, seconds: 2.2)
                let regionValidation = try validateVideo(at: regionURL, framebufferName: "region-selftest-frame.jpg")

                controller.sourceKind = .window
                controller.selectedWindowID = CGWindowID(window.windowNumber)
                controller.container = .mp4
                controller.videoCodec = .hevc
                controller.resolution = .hd720
                let formatURL = try await record(controller: controller, seconds: 2.2)
                let formatValidation = try validateVideo(
                    at: formatURL,
                    framebufferName: "format-selftest-frame.jpg",
                    expectedExtension: "mp4",
                    expectedHeight: 720,
                    acceptedCodecs: ["hvc1", "hev1"]
                )

                controller.sourceKind = .audioOnly
                controller.capturesSystemAudio = true
                controller.capturesMicrophone = false
                let soundProcess = Process()
                soundProcess.executableURL = URL(fileURLWithPath: "/bin/zsh")
                soundProcess.arguments = ["-c", "for i in {1..8}; do /usr/bin/afplay /System/Library/Sounds/Glass.aiff; done"]
                try soundProcess.run()
                let audioURL: URL
                do {
                    audioURL = try await record(controller: controller, seconds: 2.4)
                    soundProcess.terminate()
                    soundProcess.waitUntilExit()
                } catch {
                    soundProcess.terminate()
                    throw error
                }
                let audioValidation = try validateAudio(at: audioURL)

                controller.sourceKind = .audioOnly
                controller.capturesSystemAudio = true
                controller.capturesMicrophone = false
                controller.setAutoStopMinutes(nil)
                let toolSoundProcess = Process()
                toolSoundProcess.executableURL = URL(fileURLWithPath: "/bin/zsh")
                toolSoundProcess.arguments = ["-c", "for i in {1..5}; do /usr/bin/afplay /System/Library/Sounds/Glass.aiff; done"]
                try toolSoundProcess.run()
                controller.toggleRecording()
                guard await waitUntil(timeout: 12, condition: { controller.isRecording || (!controller.isBusy && controller.statusMessage.contains("失败")) }), controller.isRecording else {
                    toolSoundProcess.terminate()
                    throw AcceptanceTestError.failed("书签验收录制未启动：\(controller.statusMessage)")
                }
                try await Task.sleep(nanoseconds: 350_000_000)
                controller.addAudioBookmark()
                controller.scheduleAutoStop(after: 1.0)
                guard await waitUntil(timeout: 10, condition: { !controller.isRecording && !controller.isBusy }), let toolsURL = controller.lastOutputURL else {
                    toolSoundProcess.terminate()
                    throw AcceptanceTestError.failed("自动停止验收失败：\(controller.statusMessage)")
                }
                toolSoundProcess.terminate()
                toolSoundProcess.waitUntilExit()
                let bookmarkURL = toolsURL.deletingLastPathComponent().appendingPathComponent("\(toolsURL.lastPathComponent).重点标记.txt")
                let bookmarkText = (try? String(contentsOf: bookmarkURL, encoding: .utf8)) ?? ""
                let renamedURL = try controller.renameRecording(toolsURL, to: "自动停止书签测试")
                let renamedBookmarkURL = renamedURL.deletingLastPathComponent().appendingPathComponent("\(renamedURL.lastPathComponent).重点标记.txt")
                let renamePassed = renamedURL.lastPathComponent == "自动停止书签测试.m4a"
                    && FileManager.default.fileExists(atPath: renamedURL.path)
                    && FileManager.default.fileExists(atPath: renamedBookmarkURL.path)
                    && !FileManager.default.fileExists(atPath: toolsURL.path)
                    && !FileManager.default.fileExists(atPath: bookmarkURL.path)
                let audioToolsPassed = controller.audioBookmarks.count == 1 && !bookmarkText.isEmpty && bookmarkText.contains("重点 1") && controller.autoStopRemaining == nil && renamePassed
                let audioToolsResult: [String: Any] = [
                    "passed": audioToolsPassed,
                    "stoppedAutomatically": !controller.isRecording,
                    "bookmarkCount": controller.audioBookmarks.count,
                    "bookmarkFile": bookmarkURL.lastPathComponent,
                    "bookmarkText": bookmarkText.trimmingCharacters(in: .whitespacesAndNewlines),
                    "renamedFile": renamedURL.lastPathComponent,
                    "renameWithBookmarkPassed": renamePassed
                ]

                var dualAudioValidation: AudioValidation?
                var dualAudioPendingReason: String?
                if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                    controller.sourceKind = .audioOnly
                    controller.capturesSystemAudio = true
                    controller.capturesMicrophone = true
                    let dualSoundProcess = Process()
                    dualSoundProcess.executableURL = URL(fileURLWithPath: "/bin/zsh")
                    dualSoundProcess.arguments = ["-c", "for i in {1..8}; do /usr/bin/afplay /System/Library/Sounds/Glass.aiff; done"]
                    try dualSoundProcess.run()
                    let dualAudioURL: URL
                    do {
                        dualAudioURL = try await record(controller: controller, seconds: 2.4)
                        dualSoundProcess.terminate()
                        dualSoundProcess.waitUntilExit()
                    } catch {
                        dualSoundProcess.terminate()
                        throw error
                    }
                    dualAudioValidation = try validateAudio(at: dualAudioURL, expectedTracks: 2)
                } else {
                    dualAudioPendingReason = "待用户在系统设置中授予麦克风权限后实测"
                }

                let audioFeedback = try await runAudioFeedbackRegression(controller: controller, directory: directory)
                let audioFeedbackPassed = audioFeedback["passed"] as? Bool ?? false

                window.orderOut(nil)
                testWindow = nil

                let allPassed = windowValidation.passed && regionValidation.passed && formatValidation.passed && audioValidation.passed && audioToolsPassed && (dualAudioValidation?.passed ?? true) && syntheticAudio.passed && audioFeedbackPassed
                let payload: [String: Any] = [
                    "status": allPassed ? "ok" : "failed",
                    "screenPoints": "\(Int(screen.frame.width))x\(Int(screen.frame.height))",
                    "backingScale": screen.backingScaleFactor,
                    "window": windowValidation.dictionary(path: windowResult),
                    "region": regionValidation.dictionary(path: regionURL),
                    "hevcMP4720p": formatValidation.dictionary(path: formatURL),
                    "audioOnlyM4A": audioValidation.dictionary(path: audioURL),
                    "audioTools": audioToolsResult,
                    "audioLevelSynthetic": syntheticAudio.payload,
                    "audioFeedbackRegression": audioFeedback,
                    "dualTrackAudioM4A": dualAudioValidation.map { $0.dictionary(path: $0.url) } ?? [
                        "status": "pending-user-permission",
                        "reason": dualAudioPendingReason ?? "未执行"
                    ],
                    "regionRequest": ["x": Int(region.origin.x), "y": Int(region.origin.y), "width": Int(region.width), "height": Int(region.height)]
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
                try data.write(to: directory.appendingPathComponent("capture-selftest-result.json"), options: .atomic)
                print(String(decoding: data, as: UTF8.self))
                exit(allPassed ? 0 : 1)
            } catch {
                testWindow?.orderOut(nil)
                fputs("CAPTURE_SELFTEST_FAILED: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }

    @MainActor
    private static func presentCaptureTestWindow(_ window: NSWindow, activateApplication: Bool = true) async {
        let activationRequested = activateApplication
            ? NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            : false
        if activateApplication {
            NSApp.activate(ignoringOtherApps: true)
        }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        window.displayIfNeeded()
        if activateApplication {
            for _ in 0..<12 {
                if NSApp.isActive,
                   window.isVisible,
                   window.occlusionState.contains(.visible),
                   NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        fputs("CAPTURE_HOST activationRequested=\(activationRequested) appActive=\(NSApp.isActive) frontmost=\(frontmost?.localizedName ?? "nil") frontmostIsHost=\(frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier) visible=\(window.isVisible) occlusionVisible=\(window.occlusionState.contains(.visible)) level=\(window.level.rawValue)\n", stderr)
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    private static func outputDirectory(from arguments: [String], after flag: String) -> URL {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else {
            return FileManager.default.temporaryDirectory.appendingPathComponent("rill-recorder-\(flag)-\(UUID().uuidString)", isDirectory: true)
        }
        return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    }

    private static func post(keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        down?.flags = flags
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        up?.flags = flags
        up?.post(tap: .cghidEventTap)
    }

    private static func sendCarbonEvent(to shortcut: AppShortcut) -> OSStatus {
        var event: EventRef?
        let createStatus = CreateEvent(nil, UInt32(kEventClassKeyboard), UInt32(kEventHotKeyPressed), EventTime(0), 0, &event)
        guard createStatus == noErr, let event else { return createStatus }
        defer { ReleaseEvent(event) }
        var hotKeyID = EventHotKeyID(signature: OSType(0x42544D4B), id: shortcut.id)
        let size = MemoryLayout<EventHotKeyID>.size
        let parameterStatus = SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), size, &hotKeyID)
        guard parameterStatus == noErr else { return parameterStatus }
        return SendEventToEventTarget(event, GetApplicationEventTarget())
    }

    @MainActor
    private static func record(controller: CaptureController, seconds: Double) async throws -> URL {
        controller.toggleRecording()
        guard await waitUntil(timeout: 12, condition: { controller.isRecording || (!controller.isBusy && controller.statusMessage.contains("失败")) }) else {
            throw AcceptanceTestError.failed("录制未启动：\(controller.statusMessage)")
        }
        guard controller.isRecording else {
            throw AcceptanceTestError.failed("录制启动失败：\(controller.statusMessage)")
        }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        controller.toggleRecording()
        guard await waitUntil(timeout: 15, condition: { !controller.isRecording && !controller.isBusy }) else {
            throw AcceptanceTestError.failed("录制未正常停止：\(controller.statusMessage)")
        }
        guard let url = controller.lastOutputURL else {
            throw AcceptanceTestError.failed("录制没有输出：\(controller.statusMessage)")
        }
        return url
    }

    @MainActor
    private static func waitUntil(timeout: Double, condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    private static func validateVideo(
        at url: URL,
        framebufferName: String,
        expectedExtension: String? = nil,
        expectedHeight: Int? = nil,
        acceptedCodecs: Set<String>? = nil
    ) throws -> VideoValidation {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw AcceptanceTestError.failed("输出缺少视频轨：\(url.lastPathComponent)")
        }
        let duration = CMTimeGetSeconds(asset.duration)
        let size = track.naturalSize
        let codec = track.formatDescriptions.first.flatMap { rawDescription -> String? in
            let description = rawDescription as! CMFormatDescription
            return fourCC(description)
        } ?? "unknown"
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { throw AcceptanceTestError.failed("无法读取录制帧") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? AcceptanceTestError.failed("无法开始解码录制") }
        var frameCount = 0
        var firstPTS: Double?
        var lastPTS: Double?
        while let sample = output.copyNextSampleBuffer() {
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            if firstPTS == nil { firstPTS = pts }
            if let previous = lastPTS { _ = previous }
            lastPTS = pts
            frameCount += 1
        }
        guard reader.status == .completed else { throw reader.error ?? AcceptanceTestError.failed("视频解码未完成") }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let image = try generator.copyCGImage(at: CMTime(seconds: min(1.0, max(0.2, duration / 2)), preferredTimescale: 600), actualTime: nil)
        if let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
            try jpeg.write(to: url.deletingLastPathComponent().appendingPathComponent(framebufferName))
        }
        let rgb = centerRGB(image)
        let magenta = rgb.red > 0.52 && rgb.blue > 0.30 && rgb.green < 0.48
        let extensionMatches = expectedExtension.map { url.pathExtension.lowercased() == $0.lowercased() } ?? true
        let heightMatches = expectedHeight.map { Int(size.height.rounded()) == $0 } ?? true
        let codecMatches = acceptedCodecs.map { $0.contains(codec.lowercased()) } ?? true
        let passed = duration >= 1.0 && duration <= 4.0 && frameCount >= 20 && magenta && extensionMatches && heightMatches && codecMatches
        return VideoValidation(url: url, duration: duration, width: Int(size.width), height: Int(size.height), codec: codec, frameCount: frameCount, sampleRGB: rgb, passed: passed)
    }

    private static func validateAudio(at url: URL, expectedTracks: Int = 1) throws -> AudioValidation {
        let asset = AVURLAsset(url: url)
        let audioTracks = asset.tracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else {
            throw AcceptanceTestError.failed("纯音频输出缺少音频轨：\(url.lastPathComponent)")
        }
        let duration = CMTimeGetSeconds(asset.duration)
        let reader = try AVAssetReader(asset: asset)
        let outputs = audioTracks.map { AVAssetReaderTrackOutput(track: $0, outputSettings: nil) }
        for output in outputs {
            guard reader.canAdd(output) else { throw AcceptanceTestError.failed("无法读取纯音频输出") }
            reader.add(output)
        }
        guard reader.startReading() else { throw reader.error ?? AcceptanceTestError.failed("无法开始解码纯音频输出") }
        var buffers = 0
        for output in outputs {
            while output.copyNextSampleBuffer() != nil { buffers += 1 }
        }
        guard reader.status == .completed else { throw reader.error ?? AcceptanceTestError.failed("纯音频解码未完成") }
        let passed = url.pathExtension.lowercased() == "m4a" && duration >= 1.0 && duration <= 4.0 && buffers >= 2 && audioTracks.count == expectedTracks
        return AudioValidation(url: url, duration: duration, trackCount: audioTracks.count, decodedBuffers: buffers, passed: passed)
    }

    @MainActor
    private static func runAudioFeedbackRegression(controller: CaptureController, directory: URL) async throws -> [String: Any] {
        controller.sourceKind = .audioOnly
        controller.capturesSystemAudio = true
        controller.capturesMicrophone = false
        controller.setAutoStopMinutes(nil)

        var toneProcess = try startToneProcess()
        var phaseOneURL: URL?
        do {
            try? await Task.sleep(nanoseconds: 200_000_000)
            controller.toggleRecording()
            guard await waitUntil(timeout: 12, condition: { controller.isRecording || (!controller.isBusy && controller.statusMessage.contains("失败")) }), controller.isRecording else {
                throw AcceptanceTestError.failed("电平验收未启动：\(controller.statusMessage)")
            }
            let peakBeforePause = await waitForAudioPeak(controller: controller, kind: .system, minimum: 0.02, timeout: 2.0)
            let signalBeforePause = peakBeforePause >= 0.02
            try? await Task.sleep(nanoseconds: 500_000_000)

            controller.togglePause()
            guard controller.isPaused else {
                throw AcceptanceTestError.failed("电平验收无法暂停")
            }
            let frozenSnapshot = controller.audioLevels
            try? await Task.sleep(nanoseconds: 800_000_000)
            let pausedSnapshot = controller.audioLevels
            let frozenWhilePaused = controller.isPaused && pausedSnapshot == frozenSnapshot

            controller.togglePause()
            try? await Task.sleep(nanoseconds: 800_000_000)
            let peakAfterResume = await waitForAudioPeak(controller: controller, kind: .system, minimum: 0.02, timeout: 2.5)
            let resumedSignal = !controller.isPaused && peakAfterResume >= 0.02
            try? await Task.sleep(nanoseconds: 400_000_000)

            controller.toggleRecording()
            guard await waitUntil(timeout: 15, condition: { !controller.isRecording && !controller.isBusy }), let url = controller.lastOutputURL else {
                throw AcceptanceTestError.failed("电平验收未正常停止：\(controller.statusMessage)")
            }
            phaseOneURL = url
            let resetAfterStop = controller.audioLevels == .zero && !controller.systemAudioMuted && !controller.microphoneAudioMuted
            let validation = try validateAudio(at: url, expectedTracks: 1)
            terminate(toneProcess)

            let statePassed = signalBeforePause && frozenWhilePaused && resumedSignal && resetAfterStop && validation.passed
            let statePayload: [String: Any] = [
                "passed": statePassed,
                "peakBeforePause": peakBeforePause,
                "frozenWhilePaused": frozenWhilePaused,
                "pausedPeak": pausedSnapshot.system.peak,
                "peakAfterResume": peakAfterResume,
                "resetAfterStop": resetAfterStop,
                "file": validation.dictionary(path: url)
            ]

            toneProcess = try startToneProcess()
            try? await Task.sleep(nanoseconds: 200_000_000)
            controller.sourceKind = .audioOnly
            controller.capturesSystemAudio = true
            controller.capturesMicrophone = false
            controller.toggleRecording()
            guard await waitUntil(timeout: 12, condition: { controller.isRecording || (!controller.isBusy && controller.statusMessage.contains("失败")) }), controller.isRecording else {
                throw AcceptanceTestError.failed("静音验收未启动：\(controller.statusMessage)")
            }
            let recordingBegan = controller.recordingStartedAt ?? Date()
            _ = await waitForAudioPeak(controller: controller, kind: .system, minimum: 0.02, timeout: 2.0)
            try? await Task.sleep(nanoseconds: 250_000_000)
            let muteAt = Date().timeIntervalSince(recordingBegan)
            controller.setAudioMuted(.system, true)
            let mutedStatePassed = controller.systemAudioMuted
                && controller.audioLevels.system.isMuted
                && controller.audioLevels.system.peak == 0
                && !controller.audioLevels.system.isNoSignal
            try? await Task.sleep(nanoseconds: 900_000_000)
            let unmuteAt = Date().timeIntervalSince(recordingBegan)
            controller.setAudioMuted(.system, false)
            let unmutedStatePassed = !controller.systemAudioMuted && !controller.audioLevels.system.isMuted
            let peakAfterUnmute = await waitForAudioPeak(controller: controller, kind: .system, minimum: 0.02, timeout: 2.0)
            try? await Task.sleep(nanoseconds: 250_000_000)

            controller.toggleRecording()
            guard await waitUntil(timeout: 15, condition: { !controller.isRecording && !controller.isBusy }), let mutedURL = controller.lastOutputURL else {
                throw AcceptanceTestError.failed("静音验收未正常停止：\(controller.statusMessage)")
            }
            terminate(toneProcess)
            let mutedValidation = try validateAudio(at: mutedURL, expectedTracks: 1)
            let asset = AVURLAsset(url: mutedURL)
            let duration = CMTimeGetSeconds(asset.duration)
            let beforeEnd = min(0.32, max(0.12, muteAt - 0.12))
            let beforeWindow = AudioWindowMetrics(start: 0.03, end: beforeEnd)
            let mutedWindow = AudioWindowMetrics(start: muteAt + 0.2, end: max(muteAt + 0.23, unmuteAt - 0.2))
            let afterStart = max(0.1, duration - 0.32)
            let afterWindow = AudioWindowMetrics(start: afterStart, end: duration - 0.04)
            let beforeMetrics = try analyzeAudioWindow(at: mutedURL, window: beforeWindow)
            let mutedMetrics = try analyzeAudioWindow(at: mutedURL, window: mutedWindow)
            let afterMetrics = try analyzeAudioWindow(at: mutedURL, window: afterWindow)
            let outputSilencePassed = beforeMetrics.peak > 0.02
                && mutedMetrics.peak < 0.015
                && mutedMetrics.rootMeanSquare < 0.005
                && afterMetrics.peak > 0.02
            let mutePassed = mutedStatePassed && unmutedStatePassed && peakAfterUnmute >= 0.02 && mutedValidation.passed && outputSilencePassed
            let mutePayload: [String: Any] = [
                "passed": mutePassed,
                "mutedStateApplied": mutedStatePassed,
                "unmutedStateApplied": unmutedStatePassed,
                "peakAfterUnmute": peakAfterUnmute,
                "beforeWindow": beforeMetrics.dictionary,
                "mutedWindow": mutedMetrics.dictionary,
                "afterWindow": afterMetrics.dictionary,
                "file": mutedValidation.dictionary(path: mutedURL)
            ]

            var dualMutePayload: [String: Any] = [
                "status": "pending",
                "reason": "需要 macOS 15+ 与已授权麦克风"
            ]
            var dualMutePassed = true
            if #available(macOS 15.0, *), AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                toneProcess = try startToneProcess()
                try? await Task.sleep(nanoseconds: 200_000_000)
                controller.sourceKind = .audioOnly
                controller.capturesSystemAudio = true
                controller.capturesMicrophone = true
                controller.toggleRecording()
                guard await waitUntil(timeout: 12, condition: { controller.isRecording || (!controller.isBusy && controller.statusMessage.contains("失败")) }), controller.isRecording else {
                    throw AcceptanceTestError.failed("双轨静音验收未启动：\(controller.statusMessage)")
                }
                let dualRecordingBegan = controller.recordingStartedAt ?? Date()
                _ = await waitForAudioPeak(controller: controller, kind: .system, minimum: 0.02, timeout: 2.0)
                let dualMuteAt = Date().timeIntervalSince(dualRecordingBegan)
                controller.setAudioMuted(.system, true)
                controller.setAudioMuted(.microphone, true)
                let bothMuted = controller.systemAudioMuted
                    && controller.microphoneAudioMuted
                    && controller.audioLevels.system.isMuted
                    && controller.audioLevels.microphone.isMuted
                try? await Task.sleep(nanoseconds: 850_000_000)
                let dualUnmuteAt = Date().timeIntervalSince(dualRecordingBegan)
                controller.setAudioMuted(.system, false)
                controller.setAudioMuted(.microphone, false)
                let peakAfterDualUnmute = await waitForAudioPeak(controller: controller, kind: .system, minimum: 0.02, timeout: 2.0)
                let microphonePeak = await waitForAudioPeak(controller: controller, kind: .microphone, minimum: 0.0005, timeout: 2.0)
                try? await Task.sleep(nanoseconds: 300_000_000)
                controller.toggleRecording()
                guard await waitUntil(timeout: 15, condition: { !controller.isRecording && !controller.isBusy }), let dualMuteURL = controller.lastOutputURL else {
                    throw AcceptanceTestError.failed("双轨静音验收未正常停止：\(controller.statusMessage)")
                }
                terminate(toneProcess)
                let dualValidation = try validateAudio(at: dualMuteURL, expectedTracks: 2)
                let dualAsset = AVURLAsset(url: dualMuteURL)
                let dualDuration = CMTimeGetSeconds(dualAsset.duration)
                let dualMutedWindow = AudioWindowMetrics(
                    start: dualMuteAt + 0.2,
                    end: max(dualMuteAt + 0.23, dualUnmuteAt - 0.2)
                )
                let dualAfterWindow = AudioWindowMetrics(
                    start: max(0.1, dualDuration - 0.36),
                    end: dualDuration - 0.04
                )
                let dualMutedSystem = try analyzeAudioWindow(at: dualMuteURL, window: dualMutedWindow, trackIndex: 0)
                let dualMutedMicrophone = try analyzeAudioWindow(at: dualMuteURL, window: dualMutedWindow, trackIndex: 1)
                let dualAfterSystem = try analyzeAudioWindow(at: dualMuteURL, window: dualAfterWindow, trackIndex: 0)
                let dualAfterMicrophone = try analyzeAudioWindow(at: dualMuteURL, window: dualAfterWindow, trackIndex: 1)
                let dualFileMutePassed = dualMutedSystem.peak < 0.005
                    && dualMutedMicrophone.peak < 0.005
                    && dualAfterSystem.peak > 0.02
                    && dualAfterMicrophone.peak > 0.001
                dualMutePassed = bothMuted
                    && peakAfterDualUnmute >= 0.02
                    && microphonePeak >= 0.0005
                    && dualValidation.passed
                    && dualFileMutePassed
                dualMutePayload = [
                    "status": dualMutePassed ? "ok" : "failed",
                    "passed": dualMutePassed,
                    "bothTracksMuted": bothMuted,
                    "systemPeakAfterUnmute": peakAfterDualUnmute,
                    "microphonePeakAfterUnmute": microphonePeak,
                    "mutedWindowSystem": dualMutedSystem.dictionary,
                    "mutedWindowMicrophone": dualMutedMicrophone.dictionary,
                    "afterWindowSystem": dualAfterSystem.dictionary,
                    "afterWindowMicrophone": dualAfterMicrophone.dictionary,
                    "fileMutePassed": dualFileMutePassed,
                    "file": dualValidation.dictionary(path: dualMuteURL)
                ]
            }

            let passed = statePassed && mutePassed && dualMutePassed
            return [
                "passed": passed,
                "stateTransitions": statePayload,
                "systemMute": mutePayload,
                "dualTrackMute": dualMutePayload,
                "phaseOneFile": phaseOneURL?.lastPathComponent ?? ""
            ]
        } catch {
            terminate(toneProcess)
            if controller.isRecording { controller.toggleRecording() }
            throw error
        }
    }

    @MainActor
    private static func waitForAudioPeak(controller: CaptureController, kind: AudioTrackKind, minimum: Float, timeout: Double) async -> Float {
        let deadline = Date().addingTimeInterval(timeout)
        var maximum: Float = 0
        while Date() < deadline {
            maximum = max(maximum, controller.audioLevels.reading(for: kind).peak)
            if maximum >= minimum { return maximum }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return maximum
    }

    private static func startToneProcess() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [
            "-c",
            "trap 'kill $child 2>/dev/null; exit 0' TERM INT; while true; do /usr/bin/afplay /System/Library/Sounds/Glass.aiff & child=$!; wait $child; done"
        ]
        try process.run()
        return process
    }

    private static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        process.waitUntilExit()
    }

    private static func analyzeAudioWindow(at url: URL, window: AudioWindowMetrics, trackIndex: Int = 0) throws -> AudioWindowMetrics {
        let asset = AVURLAsset(url: url)
        let audioTracks = asset.tracks(withMediaType: .audio)
        guard audioTracks.indices.contains(trackIndex) else {
            throw AcceptanceTestError.failed("静音分析缺少音轨：\(url.lastPathComponent)")
        }
        let track = audioTracks[trackIndex]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        guard reader.canAdd(output) else {
            throw AcceptanceTestError.failed("无法创建静音分析读取器")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? AcceptanceTestError.failed("无法开始静音分析解码")
        }
        let trackStart = CMTimeGetSeconds(track.timeRange.start)
        var result = AudioWindowMetrics(start: window.start, end: window.end)
        var weightedSquares = 0.0
        while let sample = output.copyNextSampleBuffer() {
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) - trackStart
            var duration = CMTimeGetSeconds(CMSampleBufferGetDuration(sample))
            if !duration.isFinite || duration <= 0 {
                duration = Double(CMSampleBufferGetNumSamples(sample)) / 48_000
            }
            let midpoint = pts + duration / 2
            guard midpoint >= window.start, midpoint <= window.end else { continue }
            let metrics = AudioPeakAnalyzer.metrics(in: sample)
            result.bufferCount += 1
            result.sampleCount += metrics.sampleCount
            result.peak = max(result.peak, metrics.peak)
            weightedSquares += Double(metrics.rootMeanSquare * metrics.rootMeanSquare) * Double(metrics.sampleCount)
        }
        guard reader.status == .completed else {
            throw reader.error ?? AcceptanceTestError.failed("静音分析解码未完成")
        }
        result.rootMeanSquare = result.sampleCount > 0 ? Float(sqrt(weightedSquares / Double(result.sampleCount))) : 0
        return result
    }

    private static func fourCC(_ description: CMFormatDescription?) -> String {
        guard let description else { return "unknown" }
        let value = CMFormatDescriptionGetMediaSubType(description)
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "unknown"
    }

    private static func centerRGB(_ image: CGImage) -> RGBSample {
        let width = max(1, min(64, image.width / 8))
        let height = max(1, min(64, image.height / 8))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return RGBSample(red: 0, green: 0, blue: 0)
        }
        let cropWidth = CGFloat(image.width) * 0.25
        let cropHeight = CGFloat(image.height) * 0.25
        let crop = CGRect(x: (CGFloat(image.width) - cropWidth) / 2, y: (CGFloat(image.height) - cropHeight) / 2, width: cropWidth, height: cropHeight)
        guard let cropped = image.cropping(to: crop) else { return RGBSample(red: 0, green: 0, blue: 0) }
        context.interpolationQuality = .low
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
        var sums = [0.0, 0.0, 0.0]
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            sums[0] += Double(bytes[offset]) / 255
            sums[1] += Double(bytes[offset + 1]) / 255
            sums[2] += Double(bytes[offset + 2]) / 255
        }
        let pixels = Double(width * height)
        return RGBSample(red: sums[0] / pixels, green: sums[1] / pixels, blue: sums[2] / pixels)
    }

    private static func pointRGB(_ image: CGImage, x: Int, y: Int) -> RGBSample {
        let safeX = max(0, min(image.width - 1, x))
        let safeY = max(0, min(image.height - 1, y))
        guard let cropped = image.cropping(to: CGRect(x: safeX, y: safeY, width: 1, height: 1)) else {
            return RGBSample(red: 0, green: 0, blue: 0)
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return RGBSample(red: 0, green: 0, blue: 0)
        }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return RGBSample(red: Double(pixel[0]) / 255, green: Double(pixel[1]) / 255, blue: Double(pixel[2]) / 255)
    }
}

private final class CaptureTestView: NSView {
    private var phase = 0
    private var timer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            self?.phase = (self?.phase ?? 0) + 1
            self?.needsDisplay = true
        }
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedRed: 0.92, green: 0.08, blue: 0.62, alpha: 1).setFill()
        bounds.fill()
        let progress = CGFloat((phase % 20) + 1) / 20
        NSColor.white.setFill()
        NSRect(x: 40 + (bounds.width - 130) * progress, y: 24, width: 60, height: 36).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 28, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        "Rill Capture Acceptance \(phase)".draw(at: NSPoint(x: 36, y: bounds.height - 64), withAttributes: attributes)
    }
}

private struct RGBSample {
    let red: Double
    let green: Double
    let blue: Double

    var dictionary: [String: Double] { ["red": red, "green": green, "blue": blue] }
}

private struct VideoValidation {
    let url: URL
    let duration: Double
    let width: Int
    let height: Int
    let codec: String
    let frameCount: Int
    let sampleRGB: RGBSample
    let passed: Bool

    func dictionary(path: URL) -> [String: Any] {
        [
            "file": path.lastPathComponent,
            "durationSeconds": duration,
            "width": width,
            "height": height,
            "codec": codec,
            "decodedFrames": frameCount,
            "centerRGB": sampleRGB.dictionary,
            "passed": passed
        ]
    }
}

private struct AudioValidation {
    let url: URL
    let duration: Double
    let trackCount: Int
    let decodedBuffers: Int
    let passed: Bool

    func dictionary(path: URL) -> [String: Any] {
        [
            "file": path.lastPathComponent,
            "durationSeconds": duration,
            "audioTracks": trackCount,
            "decodedBuffers": decodedBuffers,
            "container": path.pathExtension.lowercased(),
            "passed": passed
        ]
    }
}

private struct AudioWindowMetrics {
    let start: Double
    let end: Double
    var peak: Float = 0
    var rootMeanSquare: Float = 0
    var sampleCount = 0
    var bufferCount = 0

    var dictionary: [String: Any] {
        [
            "startSeconds": start,
            "endSeconds": end,
            "peak": peak,
            "rms": rootMeanSquare,
            "samples": sampleCount,
            "buffers": bufferCount
        ]
    }
}

private enum AcceptanceTestError: LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message): return message
        }
    }
}
