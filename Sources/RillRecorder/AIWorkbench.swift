import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum RecognitionLanguage: String, CaseIterable, Identifiable {
    case auto
    case chinese
    case english
    case japanese
    case korean

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动检测"
        case .chinese: return "中文"
        case .english: return "English"
        case .japanese: return "日本語"
        case .korean: return "한국어"
        }
    }

    var whisperCode: String {
        switch self {
        case .auto: return "auto"
        case .chinese: return "zh"
        case .english: return "en"
        case .japanese: return "ja"
        case .korean: return "ko"
        }
    }
}

@MainActor
final class AIWorkbenchController: ObservableObject {
    @Published var selectedMediaURL: URL?
    @Published var language: RecognitionLanguage = .auto
    @Published var isWorking = false
    @Published var progress = 0.0
    @Published var status = "选择一段已录制好的视频或音频，所有识别与纪要都在本机完成。"
    @Published var srtText = ""
    @Published var minutesText = ""
    @Published var operationReport = ""
    @Published var outputURLs: [URL] = []
    @Published var redactionStyle: RedactionStyle = .opaque

    private var engineAvailable: Bool {
        (try? WhisperRunner.bundledEngineURL()) != nil &&
            (try? WhisperRunner.bundledModelURL()) != nil &&
            (try? WhisperRunner.bundledVADModelURL()) != nil
    }

    func chooseMedia() {
        let panel = NSOpenPanel()
        panel.title = "选择要生成字幕的视频或音频"
        panel.prompt = "选择"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.movie, .audio, .mpeg4Movie, .quickTimeMovie]
        if panel.runModal() == .OK, let url = panel.url {
            selectedMediaURL = url
            srtText = ""
            minutesText = ""
            operationReport = ""
            outputURLs = []
            progress = 0
            status = "已选择：\(url.lastPathComponent)"
        }
    }

    func generateAll() {
        guard !isWorking, let mediaURL = selectedMediaURL else { return }
        isWorking = true
        progress = 0.01
        outputURLs = []
        status = "正在准备本机离线处理…"
        Task {
            do {
                try await performPipeline(for: mediaURL)
                isWorking = false
                progress = 1
            } catch {
                isWorking = false
                progress = 0
                srtText = ""
                minutesText = ""
                status = error.localizedDescription
            }
        }
    }

    func revealOutputs() {
        guard let first = outputURLs.first else { return }
        NSWorkspace.shared.activateFileViewerSelecting(outputURLs.isEmpty ? [first] : outputURLs)
    }

    func redactPrivacy() {
        guard !isWorking, let mediaURL = selectedMediaURL else { return }
        isWorking = true
        progress = 0.01
        outputURLs = []
        operationReport = ""
        status = "正在准备本机隐私扫描…"
        Task {
            do {
                let directory = mediaURL.deletingLastPathComponent()
                let base = mediaURL.deletingPathExtension().lastPathComponent
                let destination = uniqueURL(in: directory, base: base, suffix: ".隐私打码", ext: "mov")
                let summary = try await PrivacyRedactor.redact(
                    sourceURL: mediaURL,
                    outputURL: destination,
                    style: redactionStyle
                ) { [weak self] value, message in
                    Task { @MainActor in
                        self?.progress = value
                        self?.status = message
                    }
                }
                outputURLs = [destination]
                operationReport = """
                隐私打码副本已保存
                文件：\(destination.lastPathComponent)
                样式：\(redactionStyle.title)
                原视频时长：\(String(format: "%.1f", summary.durationSeconds)) 秒
                扫描关键帧：\(summary.sampledKeyframes)
                识别到敏感区域：\(summary.detectedRegions) 处
                实际写入遮挡的视频帧：\(summary.maskedFrames)
                原文件保留不变；建议生成后人工复查一遍再分享。
                """
                status = "隐私打码完成：\(destination.lastPathComponent)"
                progress = 1
                isWorking = false
            } catch {
                isWorking = false
                progress = 0
                status = error.localizedDescription
            }
        }
    }

    func trimSilence() {
        guard !isWorking, let mediaURL = selectedMediaURL else { return }
        isWorking = true
        progress = 0.01
        outputURLs = []
        operationReport = ""
        status = "正在准备本机智能粗剪…"
        Task {
            do {
                let directory = mediaURL.deletingLastPathComponent()
                let base = mediaURL.deletingPathExtension().lastPathComponent
                let destination = uniqueURL(in: directory, base: base, suffix: ".智能粗剪", ext: "mov")
                let summary = try await SmartCutter.trimSilence(
                    sourceURL: mediaURL,
                    outputURL: destination
                ) { [weak self] value, message in
                    Task { @MainActor in
                        self?.progress = value
                        self?.status = message
                    }
                }
                outputURLs = [destination]
                operationReport = """
                智能粗剪副本已保存
                文件：\(destination.lastPathComponent)
                原时长：\(String(format: "%.1f", summary.originalDurationSeconds)) 秒
                去除长静音：\(String(format: "%.1f", summary.removedDurationSeconds)) 秒
                去除静音段：\(summary.removedSegmentCount) 段
                预计新时长：\(String(format: "%.1f", max(0, summary.originalDurationSeconds - summary.removedDurationSeconds))) 秒
                原文件保留不变；切点附近建议人工试听。
                """
                status = "智能粗剪完成：\(destination.lastPathComponent)"
                progress = 1
                isWorking = false
            } catch {
                isWorking = false
                progress = 0
                status = error.localizedDescription
            }
        }
    }

    private func performPipeline(for mediaURL: URL) async throws {
        guard engineAvailable else {
            throw WhisperError.bundledEngineMissing
        }
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RillRecorder-AI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let waveURL = tempDirectory.appendingPathComponent("audio.wav")
        let whisperBaseURL = tempDirectory.appendingPathComponent("subtitle")

        status = "正在解码音轨，视频画面不会上传…"
        progress = 0.03
        try await AudioExtractor.extractPCM16KWave(from: mediaURL, to: waveURL)

        let result = try await WhisperRunner.transcribe(
            waveURL: waveURL,
            outputBaseURL: whisperBaseURL,
            language: language.whisperCode
        ) { [weak self] value, message in
            self?.progress = 0.08 + value * 0.82
            self?.status = message
        }

        status = "正在整理字幕并生成本地会议纪要…"
        progress = 0.94
        let baseName = mediaURL.deletingPathExtension().lastPathComponent
        let directory = mediaURL.deletingLastPathComponent()
        let srtDestination = uniqueURL(in: directory, base: baseName, suffix: "", ext: "srt")
        let minutesDestination = uniqueURL(in: directory, base: baseName, suffix: ".纪要", ext: "md")
        try result.srt.write(to: srtDestination, atomically: true, encoding: .utf8)

        var minutes = MinuteGenerator.generate(fromSRT: result.srt, sourceName: mediaURL.lastPathComponent)
        status = "字幕完成，正在用本机 Qwen 模型整理会议纪要…"
        progress = 0.96
        if let aiSection = try? await LocalLLMRunner.refineMinutes(extractiveMinutes: minutes, transcript: result.text) {
            minutes += "\n## 本机模型整理建议\n\n"
                + "> 由应用内置 Qwen2.5-1.5B 本机模型整理，仅依据上方字幕文本。\n\n"
                + aiSection + "\n"
        } else {
            minutes += "\n## 本机模型整理建议\n\n> 本机模型本次未能返回结果，以上提取式事实底稿仍完整可用。\n"
        }
        try minutes.write(to: minutesDestination, atomically: true, encoding: .utf8)
        srtText = result.srt
        minutesText = minutes
        outputURLs = [srtDestination, minutesDestination]
        status = "已完成：\(srtDestination.lastPathComponent) 与 \(minutesDestination.lastPathComponent)"
    }

    private func uniqueURL(in directory: URL, base: String, suffix: String, ext: String) -> URL {
        var candidate = directory.appendingPathComponent(base + suffix).appendingPathExtension(ext)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base) \(index)\(suffix)").appendingPathExtension(ext)
            index += 1
        }
        return candidate
    }
}

struct AIWorkbenchView: View {
    @StateObject private var controller = AIWorkbenchController()
    private let accent = Color(red: 0.24, green: 0.5, blue: 1.0)

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 710 || proxy.size.width < 920
            ScrollView {
                VStack(spacing: compact ? 12 : 18) {
                HStack(spacing: compact ? 11 : 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: compact ? 14 : 16, style: .continuous)
                            .fill(LinearGradient(colors: [Color(red: 0.2, green: 0.52, blue: 1), Color(red: 0.35, green: 0.24, blue: 0.94)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: "captions.bubble.fill")
                            .font(compact ? .title2.weight(.semibold) : .largeTitle.weight(.semibold))
                    }
                    .frame(width: compact ? 52 : 62, height: compact ? 52 : 62)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("离线字幕、纪要与 AI 工作室")
                            .font(compact ? .title2.weight(.bold) : .title.weight(.bold))
                        Text("Whisper small 多语言模型 · 音视频与文本均留在本机")
                            .font(compact ? .caption : .subheadline)
                            .foregroundStyle(.white.opacity(0.62))
                    }
                    Spacer()
                    Text("本机离线")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 11).padding(.vertical, compact ? 4 : 6)
                        .background(Color.green.opacity(0.16), in: Capsule())
                        .foregroundStyle(Color.green.opacity(0.9))
                }

                VStack(spacing: compact ? 8 : 15) {
                    choiceRow(icon: "film.stack", title: "视频或音频文件", detail: controller.selectedMediaURL?.path ?? "尚未选择文件") {
                        Button("选择…") { controller.chooseMedia() }
                            .buttonStyle(.bordered)
                            .disabled(controller.isWorking)
                    }
                    Divider().overlay(.white.opacity(0.09))
                    choiceRow(icon: "character.bubble", title: "语音语言", detail: "自动检测适合中英混读，也可手动指定语言") {
                        Picker("", selection: $controller.language) {
                            ForEach(RecognitionLanguage.allCases) { language in Text(language.title).tag(language) }
                        }
                        .labelsHidden().frame(width: compact ? 132 : 150)
                        .disabled(controller.isWorking)
                    }
                }
                .padding(compact ? 13 : 18)
                .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))

                VStack(spacing: compact ? 9 : 14) {
                    HStack(spacing: 12) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(accent).frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("隐私打码与智能粗剪").font(.subheadline.weight(.semibold))
                            Text("对本机视频生成另存副本；原文件始终保留").font(.caption).foregroundStyle(.white.opacity(0.55))
                        }
                        Spacer()
                        Picker("", selection: $controller.redactionStyle) {
                            ForEach(RedactionStyle.allCases) { style in Text(style.title).tag(style) }
                        }
                        .labelsHidden().frame(width: 115).disabled(controller.isWorking)
                    }
                    HStack(spacing: 12) {
                        Button { controller.redactPrivacy() } label: {
                            Label("生成隐私打码副本", systemImage: "person.crop.rectangle.badge.plus")
                                .frame(maxWidth: .infinity).padding(.vertical, compact ? 7 : 10)
                        }
                        .buttonStyle(.borderedProminent).tint(accent)
                        .disabled(controller.selectedMediaURL == nil || controller.isWorking)

                        Button { controller.trimSilence() } label: {
                            Label("智能去除长静音", systemImage: "scissors")
                                .frame(maxWidth: .infinity).padding(.vertical, compact ? 7 : 10)
                        }
                        .buttonStyle(.bordered)
                        .disabled(controller.selectedMediaURL == nil || controller.isWorking)
                    }
                    Text("打码规则：中国大陆手机号、身份证号、银行卡号、邮箱、常见 API Key。画面文字识别每 0.75 秒采样一次，快速闪过的文字可能漏检，发布前仍需人工复查。")
                        .font(.caption2).foregroundStyle(.white.opacity(0.52))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(compact ? 13 : 18)
                .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))

                VStack(alignment: .leading, spacing: compact ? 7 : 11) {
                    HStack {
                        Image(systemName: controller.isWorking ? "waveform.badge.magnifyingglass" : "checkmark.shield")
                            .foregroundStyle(accent)
                        Text(controller.status)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(3)
                        Spacer()
                    }
                    ProgressView(value: controller.progress)
                        .tint(accent)
                    HStack {
                        Text("字幕：Whisper 本机推理")
                        Text("·")
                        Text("纪要：提取式底稿 + Qwen 本机模型，不调用云端服务")
                        Spacer()
                    }
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.52))
                }
                .padding(compact ? 12 : 16)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: compact ? 14 : 16, style: .continuous))

                HStack(spacing: 12) {
                    Button {
                        controller.generateAll()
                    } label: {
                        Label(controller.isWorking ? "本机处理中…" : "生成离线字幕与纪要", systemImage: "sparkles")
                            .frame(maxWidth: .infinity).padding(.vertical, compact ? 9 : 12)
                    }
                    .buttonStyle(.borderedProminent).tint(accent).controlSize(.large)
                    .disabled(controller.selectedMediaURL == nil || controller.isWorking)

                    if !controller.outputURLs.isEmpty {
                        Button { controller.revealOutputs() } label: {
                            Label("显示文件", systemImage: "folder").padding(.vertical, compact ? 9 : 12).padding(.horizontal, 8)
                        }
                        .buttonStyle(.bordered).controlSize(.large)
                    }
                }

                if !controller.srtText.isEmpty {
                    resultCard(title: "字幕预览", icon: "captions.bubble", text: controller.srtText, compact: compact)
                }
                if !controller.minutesText.isEmpty {
                    resultCard(title: "会议纪要预览", icon: "doc.text", text: controller.minutesText, compact: compact)
                }
                if !controller.operationReport.isEmpty {
                    resultCard(title: "AI 工作室处理结果", icon: "checkmark.seal", text: controller.operationReport, compact: compact)
                }
            }
            .padding(.horizontal, compact ? 20 : 28).padding(.vertical, compact ? 12 : 20)
            }
            .background(
                LinearGradient(colors: [Color(red: 0.035, green: 0.055, blue: 0.12), Color(red: 0.055, green: 0.085, blue: 0.19), Color(red: 0.08, green: 0.06, blue: 0.22)], startPoint: .topLeading, endPoint: .bottomTrailing)
            )
        }
    }

    private func choiceRow<Accessory: View>(icon: String, title: String, detail: String, @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack(spacing: 13) {
            Image(systemName: icon).font(.system(size: 15, weight: .semibold)).foregroundStyle(accent)
                .frame(width: 28, height: 28).background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.white.opacity(0.55)).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            accessory()
        }
    }

    private func resultCard(title: String, icon: String, text: String, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            HStack {
                Image(systemName: icon).foregroundStyle(accent)
                Text(title).font(.headline)
                Spacer()
            }
            ScrollView {
                Text(text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: compact ? 170 : 220)
        }
        .padding(compact ? 13 : 18)
        .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))
    }
}
