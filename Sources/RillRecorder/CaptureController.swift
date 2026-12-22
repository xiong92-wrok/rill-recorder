import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

enum ResolutionPreset: String, CaseIterable, Identifiable {
    case native
    case ultraHD
    case quadHD
    case fullHD
    case hd720

    var id: String { rawValue }

    var title: String {
        switch self {
        case .native: return "原始"
        case .ultraHD: return "4K"
        case .quadHD: return "2K"
        case .fullHD: return "1080p"
        case .hd720: return "720p"
        }
    }

    var maximumHeight: Int? {
        switch self {
        case .native: return nil
        case .ultraHD: return 2160
        case .quadHD: return 1440
        case .fullHD: return 1080
        case .hd720: return 720
        }
    }
}

enum OutputContainer: String, CaseIterable, Identifiable {
    case mov
    case mp4

    var id: String { rawValue }
    var title: String { rawValue.uppercased() }
    var fileExtension: String { rawValue }

    var fileType: AVFileType {
        switch self {
        case .mov: return .mov
        case .mp4: return .mp4
        }
    }
}

enum VideoCodec: String, CaseIterable, Identifiable {
    case h264
    case hevc

    var id: String { rawValue }
    var title: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }

    var avCodec: AVVideoCodecType {
        switch self {
        case .h264: return .h264
        case .hevc: return .hevc
        }
    }
}

enum CaptureSourceKind: String, CaseIterable, Identifiable {
    case mainDisplay
    case window
    case region
    case audioOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mainDisplay: return "主显示器"
        case .window: return "单个窗口"
        case .region: return "屏幕区域"
        case .audioOnly: return "纯音频"
        }
    }
}

struct WindowOption: Identifiable, Hashable {
    let id: CGWindowID
    let title: String
    let appName: String
    let size: CGSize

    var displayTitle: String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(appName) · \(cleanTitle.isEmpty ? "未命名窗口" : cleanTitle)"
    }
}

struct AudioBookmark: Identifiable, Equatable {
    let id = UUID()
    let time: TimeInterval
    let title: String
}

enum CaptureError: LocalizedError {
    case screenPermission
    case displayUnavailable
    case windowUnavailable
    case invalidRegion
    case microphoneUnavailable
    case microphonePermission
    case writerSetup(String)
    case noVideoFrames
    case noAudioSources
    case noMediaFrames

    var errorDescription: String? {
        switch self {
        case .screenPermission:
            return "没有屏幕录制权限。请前往“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”，允许 Rill Recorder 后重新打开应用。"
        case .displayUnavailable:
            return "没有找到可录制的主显示器。"
        case .windowUnavailable:
            return "所选窗口已关闭或不可采集，请点击“刷新窗口”后重新选择。"
        case .invalidRegion:
            return "录制区域必须位于主显示器内，且宽高至少为 64 点。"
        case .microphoneUnavailable:
            return "麦克风录制需要 macOS 15 或更新系统。当前系统可继续录制画面和系统声音。"
        case .microphonePermission:
            return "没有麦克风权限。请前往“系统设置 → 隐私与安全性 → 麦克风”，允许 Rill Recorder 后重试。"
        case .writerSetup(let detail):
            return "无法创建视频文件：\(detail)"
        case .noVideoFrames:
            return "录制流已结束，但没有收到任何视频帧。"
        case .noAudioSources:
            return "纯音频录制至少要开启“系统声音”或“麦克风”。"
        case .noMediaFrames:
            return "录制流已结束，但没有收到可写入的音视频数据。"
        }
    }
}

@MainActor
final class CaptureController: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var isPaused = false
    @Published var isBusy = false
    @Published var statusMessage = "点击“开始录制”，首次使用会请求 macOS 屏幕录制权限。"
    @Published var fps = 30
    @Published var resolution: ResolutionPreset = .fullHD
    @Published var container: OutputContainer = .mov
    @Published var videoCodec: VideoCodec = .h264
    @Published var sourceKind: CaptureSourceKind = .mainDisplay
    @Published var availableWindows: [WindowOption] = []
    @Published var selectedWindowID: CGWindowID?
    @Published var regionX = 0
    @Published var regionY = 0
    @Published var regionWidth = 1280
    @Published var regionHeight = 720
    @Published var capturesSystemAudio = true
    @Published var capturesMicrophone = false
    @Published var outputDirectory: URL
    @Published var recordingStartedAt: Date?
    @Published var lastOutputURL: URL?
    @Published var audioBookmarks: [AudioBookmark] = []
    @Published var autoStopMinutes: Int?
    @Published private(set) var autoStopRemaining: TimeInterval?
    @Published private(set) var audioLevels = AudioLevelSnapshot.zero
    @Published private(set) var systemAudioMuted = false
    @Published private(set) var microphoneAudioMuted = false
    @Published private(set) var recentRecordings: [URL] = []
    @Published private(set) var libraryRecordings: [URL] = []

    private var stream: SCStream?
    nonisolated(unsafe) private var sink: RecordingSink?
    private let captureQueue = DispatchQueue(label: "app.rillrecorder.capture", qos: .userInitiated)
    private var pauseStartedAt: Date?
    private var recordingActivity: NSObjectProtocol?
    private var autoStopTask: Task<Void, Never>?
    private var audioMonitorTask: Task<Void, Never>?
    private var libraryRefreshTask: Task<Void, Never>?
    private let automaticallyRefreshesLibrary: Bool
    private var audioLevelState = AudioLevelStateMachine()

    init(automaticallyRefreshesLibrary: Bool = true) {
        self.automaticallyRefreshesLibrary = automaticallyRefreshesLibrary
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        let base = movies ?? FileManager.default.homeDirectoryForCurrentUser
        outputDirectory = base.appendingPathComponent("Rill Recorder", isDirectory: true)
        super.init()
        if automaticallyRefreshesLibrary {
            refreshRecentRecordings()
        }
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    func togglePause() {
        guard isRecording, !isBusy else { return }
        if isPaused {
            let now = Date()
            sink?.resume()
            audioLevelState.resume(at: now)
            audioLevels = audioLevelState.snapshot(at: now)
            if let pauseStartedAt {
                let pausedDuration = now.timeIntervalSince(pauseStartedAt)
                recordingStartedAt = (recordingStartedAt ?? Date()).addingTimeInterval(pausedDuration)
            }
            pauseStartedAt = nil
            isPaused = false
            if let remaining = autoStopRemaining, remaining > 0 {
                scheduleAutoStop(after: remaining)
            }
            statusMessage = "已继续录制，暂停时段不会写入成片。"
        } else {
            let now = Date()
            sink?.pause()
            audioLevelState.pause(at: now)
            audioLevels = audioLevelState.snapshot(at: now)
            autoStopTask?.cancel()
            autoStopTask = nil
            pauseStartedAt = Date()
            isPaused = true
            statusMessage = "录制已暂停。按 \(AppShortcut.togglePause.displayName) 继续，按 \(AppShortcut.toggleRecording.displayName) 停止并保存。"
        }
    }

    func toggleSystemAudioMute() {
        setAudioMuted(.system, !systemAudioMuted)
    }

    func toggleMicrophoneMute() {
        setAudioMuted(.microphone, !microphoneAudioMuted)
    }

    func setAudioMuted(_ kind: AudioTrackKind, _ muted: Bool) {
        guard isRecording, !isBusy else { return }
        switch kind {
        case .system:
            guard capturesSystemAudio else { return }
            systemAudioMuted = muted
        case .microphone:
            guard capturesMicrophone else { return }
            microphoneAudioMuted = muted
        }
        let now = Date()
        audioLevelState.setMuted(kind, muted: muted, at: now)
        sink?.setMuted(kind, muted: muted)
        audioLevels = audioLevelState.snapshot(at: now)
    }

    func addAudioBookmark() {
        guard isRecording, !isPaused, sourceKind == .audioOnly else { return }
        let elapsed = max(0, Date().timeIntervalSince(recordingStartedAt ?? Date()))
        let bookmark = AudioBookmark(time: elapsed, title: "重点 \(audioBookmarks.count + 1)")
        audioBookmarks.append(bookmark)
        statusMessage = "已记录书签 \(bookmark.title)：\(bookmarkTimeText(elapsed))"
    }

    func setAutoStopMinutes(_ minutes: Int?) {
        autoStopMinutes = minutes
        autoStopTask?.cancel()
        autoStopTask = nil
        autoStopRemaining = minutes.map { Double($0) * 60 }
        guard isRecording, !isPaused, let seconds = autoStopRemaining, seconds > 0 else { return }
        scheduleAutoStop(after: seconds)
    }

    func scheduleAutoStop(after seconds: TimeInterval) {
        autoStopTask?.cancel()
        autoStopTask = nil
        guard isRecording, !isPaused, seconds > 0 else { return }
        autoStopRemaining = seconds
        let deadline = Date().addingTimeInterval(seconds)
        autoStopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let remaining = deadline.timeIntervalSinceNow
                self?.autoStopRemaining = max(0, remaining)
                if remaining <= 0 {
                    self?.statusMessage = "已到自动停止时间，正在保存录音…"
                    self?.stopRecording()
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    func refreshRecentRecordings() {
        guard automaticallyRefreshesLibrary else { return }
        libraryRefreshTask?.cancel()
        let directory = outputDirectory
        libraryRefreshTask = Task { [weak self] in
            let sorted = await Task.detached(priority: .utility) {
                Self.sortedRecordings(in: directory)
            }.value
            guard !Task.isCancelled else { return }
            self?.libraryRecordings = sorted
            self?.recentRecordings = Array(sorted.prefix(6))
        }
    }

    nonisolated private static func sortedRecordings(in directory: URL) -> [URL] {
        let extensions = Set(["mov", "mp4", "m4a"])
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.filter { extensions.contains($0.pathExtension.lowercased()) }
            .sorted { lhs, rhs in
                let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return left > right
            }
    }

    func openRecentRecording(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func renameRecording(_ url: URL, to requestedName: String) throws -> URL {
        let trimmed = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CaptureError.writerSetup("新文件名不能为空。") }
        guard !trimmed.contains("/") && !trimmed.contains(":") else { throw CaptureError.writerSetup("文件名不能包含路径分隔符。") }
        let originalExtension = url.pathExtension
        let fullName = (trimmed as NSString).pathExtension.isEmpty ? "\(trimmed).\(originalExtension)" : trimmed
        let destination = url.deletingLastPathComponent().appendingPathComponent(fullName)
        guard destination != url else { return url }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw CaptureError.writerSetup("目标文件已存在，未覆盖原文件。")
        }
        let oldBookmark = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).重点标记.txt")
        let newBookmark = destination.deletingLastPathComponent().appendingPathComponent("\(destination.lastPathComponent).重点标记.txt")
        try FileManager.default.moveItem(at: url, to: destination)
        do {
            if FileManager.default.fileExists(atPath: oldBookmark.path) {
                guard !FileManager.default.fileExists(atPath: newBookmark.path) else {
                    throw CaptureError.writerSetup("对应的书签文件已存在。")
                }
                try FileManager.default.moveItem(at: oldBookmark, to: newBookmark)
            }
        } catch {
            try? FileManager.default.moveItem(at: destination, to: url)
            throw error
        }
        if lastOutputURL == url { lastOutputURL = destination }
        refreshRecentRecordings()
        return destination
    }

    func refreshAvailableWindows() {
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let ownBundle = Bundle.main.bundleIdentifier
                let options = content.windows.filter { window in
                    window.frame.width >= 240 && window.frame.height >= 160 &&
                    window.owningApplication?.bundleIdentifier != ownBundle
                }.map { window in
                    WindowOption(
                        id: window.windowID,
                        title: window.title ?? "",
                        appName: window.owningApplication?.applicationName ?? "应用",
                        size: window.frame.size
                    )
                }.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
                await MainActor.run {
                    self.availableWindows = options
                    if self.selectedWindowID == nil { self.selectedWindowID = options.first?.id }
                }
            } catch {
                await MainActor.run {
                    self.statusMessage = "无法读取可选窗口：\(error.localizedDescription)"
                }
            }
        }
    }

    func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择 Rill Recorder 保存目录"
        panel.prompt = "选择"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = outputDirectory
        if panel.runModal() == .OK, let url = panel.url {
            outputDirectory = url
        }
    }

    func beginRegionSelection() {
        guard !isRecording, !isBusy else { return }
        let mainDisplayID = CGMainDisplayID()
        let screen = NSScreen.screens.first { candidate in
            let number = candidate.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return number?.uint32Value == mainDisplayID
        } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            statusMessage = "没有找到可用的主显示器。"
            return
        }
        statusMessage = "请在屏幕上拖动鼠标选择录制区域，按 Esc 取消。"
        RegionSelectionOverlay.shared.begin(on: screen) { [weak self] region in
            guard let self else { return }
            guard let region else {
                self.statusMessage = "已取消区域选择，原坐标保持不变。"
                return
            }
            self.regionX = Int(region.origin.x)
            self.regionY = Int(region.origin.y)
            self.regionWidth = max(64, Int(region.width))
            self.regionHeight = max(64, Int(region.height))
            self.statusMessage = "已选择录制区域：\(self.regionWidth)×\(self.regionHeight) 点。"
        }
    }

    func revealLastRecording() {
        guard let url = lastOutputURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func startRecording() {
        guard !isBusy else { return }
        isBusy = true
        statusMessage = "正在检查权限并准备采集流…"
        Task {
            do {
                try await performStart()
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    self.isRecording = false
                    self.recordingStartedAt = nil
                    self.resetAudioMonitoring()
                    self.statusMessage = error.localizedDescription
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.requestUserAttention(.criticalRequest)
                }
            }
        }
    }

    private func performStart() async throws {
        if sourceKind == .audioOnly && !capturesSystemAudio && !capturesMicrophone {
            throw CaptureError.noAudioSources
        }

        if !CGPreflightScreenCaptureAccess() {
            let grantedNow = CGRequestScreenCaptureAccess()
            if !grantedNow && !CGPreflightScreenCaptureAccess() {
                throw CaptureError.screenPermission
            }
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.screenPermission
        }

        let mainDisplayID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainDisplayID }) ?? content.displays.first else {
            throw CaptureError.displayUnavailable
        }

        if capturesMicrophone {
            guard #available(macOS 15.0, *) else { throw CaptureError.microphoneUnavailable }
            guard await requestMicrophoneAccess() else { throw CaptureError.microphonePermission }
        }

        let filter: SCContentFilter
        let dimensions: (width: Int, height: Int)
        var configuredRegion: CGRect?
        let backingScale = NSScreen.main?.backingScaleFactor ?? 2

        switch sourceKind {
        case .mainDisplay:
            dimensions = outputDimensions(displayWidth: display.width, displayHeight: display.height)
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        case .window:
            guard let selectedWindowID,
                  let window = content.windows.first(where: { $0.windowID == selectedWindowID }) else {
                throw CaptureError.windowUnavailable
            }
            let pixelWidth = max(64, Int((window.frame.width * backingScale).rounded()))
            let pixelHeight = max(64, Int((window.frame.height * backingScale).rounded()))
            dimensions = outputDimensions(displayWidth: pixelWidth, displayHeight: pixelHeight)
            filter = SCContentFilter(desktopIndependentWindow: window)
        case .region:
            let region = CGRect(x: regionX, y: regionY, width: regionWidth, height: regionHeight)
            let displayBounds = CGRect(x: 0, y: 0, width: display.width, height: display.height)
            guard region.width >= 64, region.height >= 64, displayBounds.contains(region) else {
                throw CaptureError.invalidRegion
            }
            configuredRegion = region
            dimensions = outputDimensions(
                displayWidth: Int((region.width * backingScale).rounded()),
                displayHeight: Int((region.height * backingScale).rounded())
            )
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        case .audioOnly:
            dimensions = (64, 64)
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        }

        let configuration = SCStreamConfiguration()
        configuration.width = dimensions.width
        configuration.height = dimensions.height
        if let configuredRegion { configuration.sourceRect = configuredRegion }
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        configuration.queueDepth = 5
        configuration.showsCursor = true
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.capturesAudio = capturesSystemAudio
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = true
        if capturesMicrophone {
            if #available(macOS 15.0, *) {
                configuration.captureMicrophone = true
            }
        }

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = uniqueOutputURL()
        let isAudioOnly = sourceKind == .audioOnly
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: isAudioOnly ? .m4a : container.fileType)
        } catch {
            throw CaptureError.writerSetup(error.localizedDescription)
        }

        var videoInput: AVAssetWriterInput?
        if !isAudioOnly {
            let pixels = dimensions.width * dimensions.height
            let bitrate = min(24_000_000, max(4_000_000, pixels * fps / 5))
            var compressionProperties: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2
            ]
            if videoCodec == .h264 {
                compressionProperties[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            }
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: videoCodec.avCodec,
                AVVideoWidthKey: dimensions.width,
                AVVideoHeightKey: dimensions.height,
                AVVideoCompressionPropertiesKey: compressionProperties
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                throw CaptureError.writerSetup("视频编码器拒绝了当前画面参数。")
            }
            writer.add(input)
            videoInput = input
        }

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 2,
            AVSampleRateKey: 48_000,
            AVEncoderBitRateKey: 192_000
        ]
        func makeAudioInput(label: String) throws -> AVAssetWriterInput {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                throw CaptureError.writerSetup("\(label)编码器拒绝了当前声音参数。")
            }
            writer.add(input)
            return input
        }
        let audioInput = capturesSystemAudio ? try makeAudioInput(label: "系统声音") : nil
        let microphoneInput = capturesMicrophone ? try makeAudioInput(label: "麦克风") : nil

        let newSink = RecordingSink(
            writer: writer,
            videoInput: videoInput,
            audioInput: audioInput,
            microphoneInput: microphoneInput,
            outputURL: outputURL,
            onAudioPeak: { [weak self] kind, peak in
                Task { @MainActor [weak self] in
                    self?.receiveAudioPeak(kind, peak: peak)
                }
            }
        )
        let newStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        if !isAudioOnly {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        }
        if capturesSystemAudio {
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: captureQueue)
        }
        if capturesMicrophone {
            if #available(macOS 15.0, *) {
                try newStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: captureQueue)
            }
        }

        do {
            try await newStream.startCapture()
        } catch {
            newSink.cancel()
            throw error
        }

        stream = newStream
        sink = newSink
        lastOutputURL = nil
        recordingStartedAt = Date()
        pauseStartedAt = nil
        isPaused = false
        audioBookmarks = []
        isRecording = true
        isBusy = false
        systemAudioMuted = false
        microphoneAudioMuted = false
        let now = Date()
        audioLevelState.start(
            systemEnabled: capturesSystemAudio,
            microphoneEnabled: capturesMicrophone,
            at: now
        )
        audioLevels = audioLevelState.snapshot(at: now)
        beginAudioMonitorUpdates()
        beginSleepPrevention()
        if let autoStopMinutes {
            scheduleAutoStop(after: Double(autoStopMinutes) * 60)
        }
        let audioSummary = [capturesSystemAudio ? "系统声音" : nil, capturesMicrophone ? "麦克风" : nil].compactMap { $0 }.joined(separator: " + ")
        if isAudioOnly {
            statusMessage = "纯音频录制中：\(audioSummary) · M4A AAC 48 kHz · 完成后自动保存"
        } else {
            statusMessage = "录制中：\(dimensions.width)×\(dimensions.height) · \(fps) fps · \(videoCodec.title) \(container.title) · \(audioSummary.isEmpty ? "无声音" : audioSummary) · 完成后自动保存"
        }
    }

    private func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in continuation.resume(returning: granted) }
            }
        default:
            return false
        }
    }

    private func stopRecording() {
        guard !isBusy, let currentStream = stream, let currentSink = sink else { return }
        CameraPiPController.shared.end()
        isBusy = true
        statusMessage = "正在停止采集并封存文件…"
        Task {
            do {
                try await currentStream.stopCapture()
            } catch {
                // Writer finalization below still determines whether a playable file exists.
            }

            let result = await currentSink.finish()
            await MainActor.run {
                self.endSleepPrevention()
                self.autoStopTask?.cancel()
                self.autoStopTask = nil
                self.autoStopRemaining = nil
                self.stream = nil
                self.sink = nil
                self.isRecording = false
                self.isPaused = false
                self.pauseStartedAt = nil
                self.isBusy = false
                self.recordingStartedAt = nil
                self.resetAudioMonitoring()
                switch result {
                case .success(let url):
                    if self.sourceKind == .audioOnly, !self.audioBookmarks.isEmpty {
                        let bookmarkURL = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).重点标记.txt")
                        let lines = self.audioBookmarks.map { "\(self.bookmarkTimeText($0.time))\t\($0.title)" }.joined(separator: "\n") + "\n"
                        try? lines.write(to: bookmarkURL, atomically: true, encoding: .utf8)
                    }
                    self.lastOutputURL = url
                    self.refreshRecentRecordings()
                    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                    self.statusMessage = "已保存：\(url.lastPathComponent) · \(self.byteText(size))"
                case .failure(let error):
                    self.statusMessage = "保存失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func outputDimensions(displayWidth: Int, displayHeight: Int) -> (width: Int, height: Int) {
        let sourceWidth = max(2, displayWidth)
        let sourceHeight = max(2, displayHeight)
        guard let maximumHeight = resolution.maximumHeight, sourceHeight > maximumHeight else {
            return (even(sourceWidth), even(sourceHeight))
        }
        let scale = Double(maximumHeight) / Double(sourceHeight)
        return (even(Int((Double(sourceWidth) * scale).rounded())), even(maximumHeight))
    }

    private func even(_ value: Int) -> Int {
        max(2, value - (value % 2))
    }

    private func uniqueOutputURL() -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let isAudioOnly = sourceKind == .audioOnly
        let base = "\(isAudioOnly ? "RillRecorderAudio" : "RillRecorder")-\(formatter.string(from: Date()))"
        let fileExtension = isAudioOnly ? "m4a" : container.fileExtension
        var candidate = outputDirectory.appendingPathComponent(base).appendingPathExtension(fileExtension)
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = outputDirectory.appendingPathComponent("\(base)-\(suffix)").appendingPathExtension(fileExtension)
            suffix += 1
        }
        return candidate
    }

    private func beginSleepPrevention() {
        endSleepPrevention()
        recordingActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Rill Recorder 正在录制屏幕和音频"
        )
    }

    private func endSleepPrevention() {
        if let recordingActivity {
            ProcessInfo.processInfo.endActivity(recordingActivity)
            self.recordingActivity = nil
        }
    }

    private func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func bookmarkTimeText(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d:%02d", whole / 3600, (whole % 3600) / 60, whole % 60)
    }

    private func receiveAudioPeak(_ kind: AudioTrackKind, peak: Float) {
        guard isRecording else { return }
        let now = Date()
        audioLevelState.record(kind, peak: peak, at: now)
        audioLevels = audioLevelState.snapshot(at: now)
    }

    private func beginAudioMonitorUpdates() {
        audioMonitorTask?.cancel()
        audioMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isRecording else { break }
                let now = Date()
                self.audioLevelState.tick(at: now)
                self.audioLevels = self.audioLevelState.snapshot(at: now)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    private func resetAudioMonitoring() {
        audioMonitorTask?.cancel()
        audioMonitorTask = nil
        audioLevelState.stop()
        audioLevels = .zero
        systemAudioMuted = false
        microphoneAudioMuted = false
    }
}

extension CaptureController: SCStreamOutput, SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        sink?.append(sampleBuffer, type: type)
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.isRecording else { return }
            self.statusMessage = "采集流异常中断：\(error.localizedDescription)"
        }
    }
}

private final class RecordingSink: @unchecked Sendable {
    enum FinishResult {
        case success(URL)
        case failure(Error)
    }

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput?
    private let audioInput: AVAssetWriterInput?
    private let microphoneInput: AVAssetWriterInput?
    private let outputURL: URL
    private let onAudioPeak: @Sendable (AudioTrackKind, Float) -> Void
    private let lock = NSLock()
    private var sessionStarted = false
    private var finishing = false
    private var receivedVideo = false
    private var receivedAudio = false
    private var isPaused = false
    private var pauseStartedHostSeconds: Double?
    private var accumulatedPauseSeconds = 0.0
    private var systemMuted = false
    private var microphoneMuted = false
    private var lastSystemLevelReport = 0.0
    private var lastMicrophoneLevelReport = 0.0
    private let timescale: CMTimeScale = 48_000

    init(
        writer: AVAssetWriter,
        videoInput: AVAssetWriterInput?,
        audioInput: AVAssetWriterInput?,
        microphoneInput: AVAssetWriterInput?,
        outputURL: URL,
        onAudioPeak: @escaping @Sendable (AudioTrackKind, Float) -> Void
    ) {
        self.writer = writer
        self.videoInput = videoInput
        self.audioInput = audioInput
        self.microphoneInput = microphoneInput
        self.outputURL = outputURL
        self.onAudioPeak = onAudioPeak
    }

    func pause() {
        lock.lock()
        defer { lock.unlock() }
        guard !finishing, !isPaused else { return }
        isPaused = true
        pauseStartedHostSeconds = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
    }

    func resume() {
        lock.lock()
        defer { lock.unlock() }
        guard !finishing, isPaused else { return }
        let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        let started = pauseStartedHostSeconds ?? now
        accumulatedPauseSeconds += max(0, now - started)
        pauseStartedHostSeconds = nil
        isPaused = false
    }

    func setMuted(_ kind: AudioTrackKind, muted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        switch kind {
        case .system: systemMuted = muted
        case .microphone: microphoneMuted = muted
        }
    }

    func append(_ sampleBuffer: CMSampleBuffer, type: SCStreamOutputType) {
        lock.lock()
        defer { lock.unlock() }
        guard !finishing, writer.status == .unknown || writer.status == .writing else { return }
        guard !isPaused else { return }

        let audioKind: AudioTrackKind?
        switch type {
        case .audio: audioKind = .system
        case .microphone: audioKind = .microphone
        default: audioKind = nil
        }
        if let audioKind, CMSampleBufferDataIsReady(sampleBuffer) {
            let peak = AudioPeakAnalyzer.peak(in: sampleBuffer)
            let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
            switch audioKind {
            case .system:
                if now - lastSystemLevelReport >= 0.05 || peak >= AudioLevelStateMachine.nearClippingThreshold {
                    lastSystemLevelReport = now
                    onAudioPeak(.system, peak)
                }
            case .microphone:
                if now - lastMicrophoneLevelReport >= 0.05 || peak >= AudioLevelStateMachine.nearClippingThreshold {
                    lastMicrophoneLevelReport = now
                    onAudioPeak(.microphone, peak)
                }
            }
        }

        if type == .screen {
            guard isCompleteVideoFrame(sampleBuffer) else { return }
            receivedVideo = true
        }
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard timestamp.isValid else { return }

        let timedBuffer: CMSampleBuffer
        if accumulatedPauseSeconds > 0.0005 {
            guard let adjusted = retimedSampleBuffer(sampleBuffer, subtractSeconds: accumulatedPauseSeconds) else { return }
            timedBuffer = adjusted
        } else {
            timedBuffer = sampleBuffer
        }
        let adjustedTimestamp = CMSampleBufferGetPresentationTimeStamp(timedBuffer)

        let isMuted = (audioKind == .system && systemMuted) || (audioKind == .microphone && microphoneMuted)
        let bufferToAppend: CMSampleBuffer
        if isMuted {
            guard let silentBuffer = AudioSilenceFactory.makeSilentCopy(of: timedBuffer) else { return }
            bufferToAppend = silentBuffer
        } else {
            bufferToAppend = timedBuffer
        }

        if !sessionStarted {
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: adjustedTimestamp)
            sessionStarted = true
        }

        switch type {
        case .screen:
            if let videoInput, videoInput.isReadyForMoreMediaData {
                videoInput.append(bufferToAppend)
            }
        case .audio:
            if let audioInput, audioInput.isReadyForMoreMediaData {
                if audioInput.append(bufferToAppend) { receivedAudio = true }
            }
        case .microphone:
            if let microphoneInput, microphoneInput.isReadyForMoreMediaData {
                if microphoneInput.append(bufferToAppend) { receivedAudio = true }
            }
        default:
            break
        }
    }

    func finish() async -> FinishResult {
        await withCheckedContinuation { continuation in
            lock.lock()
            if finishing {
                lock.unlock()
                continuation.resume(returning: .failure(CaptureError.writerSetup("录制文件正在由另一任务封存。")))
                return
            }
            finishing = true
            let hadMedia = receivedVideo || receivedAudio
            let started = sessionStarted
            if started {
                videoInput?.markAsFinished()
                audioInput?.markAsFinished()
                microphoneInput?.markAsFinished()
            }
            lock.unlock()

            guard hadMedia, started else {
                writer.cancelWriting()
                continuation.resume(returning: .failure(videoInput == nil ? CaptureError.noMediaFrames : CaptureError.noVideoFrames))
                return
            }

            writer.finishWriting { [writer, outputURL] in
                if writer.status == .completed {
                    continuation.resume(returning: .success(outputURL))
                } else {
                    continuation.resume(returning: .failure(writer.error ?? CaptureError.writerSetup("视频封装未完成。")))
                }
            }
        }
    }

    func cancel() {
        lock.lock()
        finishing = true
        if writer.status == .writing {
            writer.cancelWriting()
        }
        lock.unlock()
    }

    private func isCompleteVideoFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else {
            return false
        }
        return status == .complete
    }

    private func retimedSampleBuffer(_ sampleBuffer: CMSampleBuffer, subtractSeconds: Double) -> CMSampleBuffer? {
        let originalPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let originalDuration = CMSampleBufferGetDuration(sampleBuffer)
        let adjustment = CMTime(seconds: subtractSeconds, preferredTimescale: timescale)
        var timingCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &timingCount)
        var timings = [CMSampleTimingInfo](
            repeating: CMSampleTimingInfo(
                duration: originalDuration.isValid ? originalDuration : .invalid,
                presentationTimeStamp: CMTimeMaximum(.zero, CMTimeSubtract(originalPTS, adjustment)),
                decodeTimeStamp: .invalid
            ),
            count: max(1, timingCount)
        )
        if timingCount > 0 {
            CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: timingCount, arrayToFill: &timings, entriesNeededOut: &timingCount)
            for index in timings.indices {
                if timings[index].presentationTimeStamp.isValid {
                    timings[index].presentationTimeStamp = CMTimeMaximum(.zero, CMTimeSubtract(timings[index].presentationTimeStamp, adjustment))
                }
                if timings[index].decodeTimeStamp.isValid {
                    timings[index].decodeTimeStamp = CMTimeMaximum(.zero, CMTimeSubtract(timings[index].decodeTimeStamp, adjustment))
                }
            }
        }
        var copiedTimings = timings
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: max(1, timingCount),
            sampleTimingArray: &copiedTimings,
            sampleBufferOut: &copy
        )
        return status == noErr ? copy : nil
    }
}
