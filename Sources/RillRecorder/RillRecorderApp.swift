import AppKit
import SwiftUI

@main
struct RillRecorderMain {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--self-test") {
            SelfTest.run(arguments: arguments)
        } else if arguments.contains("--hotkey-selftest") {
            AcceptanceTests.runHotKeyTest(arguments: arguments)
        } else if arguments.contains("--capture-selftest") {
            AcceptanceTests.runCaptureTest(arguments: arguments)
        } else if arguments.contains("--audio-level-selftest") {
            AcceptanceTests.runAudioLevelTest(arguments: arguments)
        } else if arguments.contains("--annotation-selftest") {
            AcceptanceTests.runAnnotationTest(arguments: arguments)
        } else if arguments.contains("--camera-pip-selftest") {
            AcceptanceTests.runCameraPiPSelfTest(arguments: arguments)
        } else if arguments.contains("--ai-selftest") {
            SelfTest.runAITest(arguments: arguments)
        } else if arguments.contains("--whisper-selftest") {
            SelfTest.runWhisperOnlyTest(arguments: arguments)
        } else if arguments.contains("--media-selftest") {
            SelfTest.runMediaFeatureTest(arguments: arguments)
        } else {
            RillRecorderApp.main()
        }
    }
}

struct RillRecorderApp: App {
    @StateObject private var capture = CaptureController()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(capture)
                .onAppear {
                    GlobalHotKeyManager.shared.install(
                        toggleRecording: { capture.toggleRecording() },
                        togglePause: { capture.togglePause() },
                        addBookmark: { capture.addAudioBookmark() }
                    )
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1040, height: 680)
        .commands {
            CommandMenu("录制") {
                Button(capture.isRecording ? "停止录制" : "开始录制") {
                    capture.toggleRecording()
                }
                .keyboardShortcut(capture.isRecording ? KeyEquivalent(".") : KeyEquivalent("\r"), modifiers: [.command])

                Button(capture.isPaused ? "继续录制" : "暂停录制") {
                    capture.togglePause()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!capture.isRecording || capture.isBusy)

                Button("在访达中显示上次成片") {
                    capture.revealLastRecording()
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(capture.lastOutputURL == nil)
            }
        }
    }
}

struct RootView: View {
    @State private var section = 0

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 760
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Picker("工作区", selection: $section) {
                        Label("录制工作台", systemImage: "record.circle").tag(0)
                        Label("字幕与纪要", systemImage: "captions.bubble").tag(1)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: compact ? 300 : 330)
                    Spacer()
                }
                .padding(.horizontal, compact ? 18 : 24)
                .padding(.top, compact ? 22 : 32)
                .padding(.bottom, compact ? 6 : 9)
                .background(Color(red: 0.035, green: 0.055, blue: 0.12))

                if section == 0 {
                    ContentView()
                } else {
                    AIWorkbenchView()
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
            .background(Color(red: 0.035, green: 0.055, blue: 0.12))
            .preferredColorScheme(.dark)
        }
        .background(WindowFitConfigurator())
    }
}

struct ContentView: View {
    @EnvironmentObject private var capture: CaptureController
    @StateObject private var cameraPiP = CameraPiPController.shared
    @State private var showLibrary = false

    private let accent = Color(red: 0.16, green: 0.43, blue: 0.94)

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 710 || proxy.size.width < 920
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.035, green: 0.055, blue: 0.12),
                        Color(red: 0.055, green: 0.085, blue: 0.19),
                        Color(red: 0.08, green: 0.06, blue: 0.22)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: compact ? 12 : 18) {
                        header(compact: compact)
                        statusCard(compact: compact)
                        audioMonitorCard(compact: compact)
                        settingsCard(compact: compact)
                        actionArea(compact: compact)
                        scopeNote(compact: compact)
                    }
                    .padding(.horizontal, compact ? 20 : 28)
                    .padding(.vertical, compact ? 12 : 20)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func header(compact: Bool) -> some View {
        HStack(spacing: compact ? 11 : 14) {
            ZStack {
                RoundedRectangle(cornerRadius: compact ? 14 : 16, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.2, green: 0.5, blue: 1), Color(red: 0.34, green: 0.24, blue: 0.92)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "record.circle")
                    .font(compact ? .title2.weight(.semibold) : .largeTitle.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: compact ? 52 : 62, height: compact ? 52 : 62)

            VStack(alignment: .leading, spacing: 3) {
                Text("Rill Recorder")
                    .font(compact ? .title2.weight(.bold) : .title.weight(.bold))
                Text("本机屏幕与纯音频录制工作台 · 原生 macOS 重构原型")
                    .font(compact ? .caption : .subheadline)
                    .foregroundStyle(.white.opacity(0.62))
            }

            Spacer()

            Text("v0.14.0")
                .font(.caption.weight(.semibold).monospaced())
                .padding(.horizontal, 11)
                .padding(.vertical, compact ? 4 : 6)
                .background(.white.opacity(0.08), in: Capsule())
        }
    }

    private func statusCard(compact: Bool) -> some View {
        HStack(spacing: compact ? 11 : 15) {
            ZStack {
                Circle()
                    .fill((capture.isRecording ? Color.red : Color.green).opacity(0.18))
                Circle()
                    .fill(capture.isRecording ? Color.red : Color.green)
                    .frame(width: 11, height: 11)
            }
            .frame(width: compact ? 36 : 42, height: compact ? 36 : 42)

            VStack(alignment: .leading, spacing: compact ? 2 : 4) {
                Text(capture.isRecording ? (capture.isPaused ? "已暂停" : "正在录制") : "等待开始")
                    .font(compact ? .headline : .title3.weight(.semibold))
                Text(capture.statusMessage)
                    .font(compact ? .caption : .subheadline)
                    .foregroundStyle(.white.opacity(0.64))
                    .lineLimit(2)
            }

            Spacer()

            if capture.isRecording {
                TimelineView(.periodic(from: capture.recordingStartedAt ?? Date(), by: 1)) { context in
                    Text(formattedDuration(from: capture.recordingStartedAt ?? Date(), to: context.date))
                        .font(compact ? .title3.weight(.semibold).monospaced() : .title2.weight(.semibold).monospaced())
                        .contentTransition(.numericText())
                }
            }
        }
        .padding(compact ? 13 : 18)
        .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))
    }

    private func settingsCard(compact: Bool) -> some View {
        VStack(spacing: compact ? 8 : 15) {
            settingRow(icon: capture.sourceKind == .audioOnly ? "waveform" : "rectangle.inset.filled", title: capture.sourceKind == .audioOnly ? "录制模式" : "画面来源", detail: capture.sourceKind == .audioOnly ? "仅保存声音，输出 M4A AAC 音频" : "主显示器、单个应用窗口或自定义区域") {
                Picker("", selection: $capture.sourceKind) {
                    ForEach(CaptureSourceKind.allCases) { kind in Text(kind.title).tag(kind) }
                }
                .labelsHidden()
                .frame(width: compact ? 132 : 150)
                .disabled(capture.isRecording)
                .onChange(of: capture.sourceKind) { newValue in
                    if newValue == .window { capture.refreshAvailableWindows() }
                }
            }

            if capture.sourceKind == .window {
                Divider().overlay(.white.opacity(0.09))
                settingRow(icon: "macwindow", title: "目标窗口", detail: "只采集所选窗口；窗口关闭后需重新选择") {
                    HStack(spacing: 8) {
                        Picker("", selection: $capture.selectedWindowID) {
                            if capture.availableWindows.isEmpty { Text("点击刷新").tag(Optional<CGWindowID>.none) }
                            ForEach(capture.availableWindows) { window in
                                Text(window.displayTitle).tag(Optional(window.id))
                            }
                        }
                        .labelsHidden().frame(width: compact ? 160 : 190)
                        .disabled(capture.isRecording)
                        Button("刷新") { capture.refreshAvailableWindows() }
                            .buttonStyle(.bordered).disabled(capture.isRecording)
                    }
                }
            }

            if capture.sourceKind == .region {
                Divider().overlay(.white.opacity(0.09))
                settingRow(icon: "viewfinder", title: "区域坐标", detail: "左上角为坐标原点，宽高至少 64") {
                    HStack(spacing: 6) {
                        labeledNumber("X", value: $capture.regionX)
                        labeledNumber("Y", value: $capture.regionY)
                        labeledNumber("宽", value: $capture.regionWidth)
                        labeledNumber("高", value: $capture.regionHeight)
                    }
                    .disabled(capture.isRecording)
                }
                HStack(spacing: 10) {
                    Text("可以直接在主显示器上拖动鼠标框选区域")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.55))
                    Spacer()
                    Button { capture.beginRegionSelection() } label: {
                        Label("拖选区域", systemImage: "viewfinder")
                    }
                    .buttonStyle(.bordered)
                    .disabled(capture.isRecording)
                }
                .padding(.leading, 39)
            }

            if capture.sourceKind != .audioOnly {
                Divider().overlay(.white.opacity(0.09))

                settingRow(icon: "film", title: "帧率", detail: "高帧率会增加编码负载") {
                    Picker("", selection: $capture.fps) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: compact ? 142 : 160)
                    .disabled(capture.isRecording)
                }

                Divider().overlay(.white.opacity(0.09))

                settingRow(icon: "4k", title: "画质与格式", detail: "\(capture.resolution.title) · \(capture.videoCodec.title) · \(capture.container.title)") {
                    HStack(spacing: 6) {
                        Picker("", selection: $capture.resolution) {
                            ForEach(ResolutionPreset.allCases) { preset in Text(preset.title).tag(preset) }
                        }
                        .labelsHidden()
                        .frame(width: compact ? 74 : 84)
                        .disabled(capture.isRecording)

                        Picker("", selection: $capture.videoCodec) {
                            ForEach(VideoCodec.allCases) { codec in Text(codec.title).tag(codec) }
                        }
                        .labelsHidden()
                        .frame(width: compact ? 78 : 88)
                        .disabled(capture.isRecording)

                        Picker("", selection: $capture.container) {
                            ForEach(OutputContainer.allCases) { container in Text(container.title).tag(container) }
                        }
                        .labelsHidden()
                        .frame(width: compact ? 68 : 76)
                        .disabled(capture.isRecording)
                    }
                }
            } else {
                Divider().overlay(.white.opacity(0.09))
                settingRow(icon: "music.note", title: "音频格式", detail: "M4A 容器 · AAC · 48 kHz · 保留独立音轨") {
                    Text("M4A").font(.subheadline.monospaced().weight(.semibold))
                }
                Divider().overlay(.white.opacity(0.09))
                settingRow(icon: "timer", title: "自动停止", detail: "暂停时同步暂停倒计时") {
                    Picker("", selection: Binding(
                        get: { capture.autoStopMinutes },
                        set: { capture.setAutoStopMinutes($0) }
                    )) {
                        Text("关闭").tag(Optional<Int>.none)
                        Text("1 分钟").tag(Optional(1))
                        Text("5 分钟").tag(Optional(5))
                        Text("15 分钟").tag(Optional(15))
                        Text("30 分钟").tag(Optional(30))
                    }
                    .labelsHidden()
                    .frame(width: compact ? 108 : 120)
                    .disabled(capture.isRecording)
                }
            }

            Divider().overlay(.white.opacity(0.09))

            settingRow(icon: "speaker.wave.2.fill", title: "系统声音", detail: "采集电脑正在播放的声音 · 48 kHz 立体声 · 不上传") {
                Toggle("", isOn: $capture.capturesSystemAudio)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(capture.isRecording)
            }

            Divider().overlay(.white.opacity(0.09))

            settingRow(icon: "mic.fill", title: "麦克风", detail: "与系统声音分别写入音轨，由播放器混合；需要 macOS 15+") {
                Toggle("", isOn: $capture.capturesMicrophone)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(capture.isRecording)
            }

            Divider().overlay(.white.opacity(0.09))

            settingRow(icon: "folder.fill", title: "保存位置", detail: capture.outputDirectory.path) {
                Button("选择…") { capture.chooseOutputDirectory() }
                    .buttonStyle(.bordered)
                    .disabled(capture.isRecording)
            }
        }
        .padding(compact ? 13 : 18)
        .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))
    }

    private func audioMonitorCard(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 11) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .foregroundStyle(accent)
                Text("实时音频电平")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(capture.isRecording ? (capture.isPaused ? "暂停 · 读数冻结" : "20 Hz 峰值更新") : "等待录制")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.52))
            }

            if capture.capturesSystemAudio {
                audioLevelRow(.system, compact: compact)
            }
            if capture.capturesSystemAudio && capture.capturesMicrophone {
                Divider().overlay(.white.opacity(0.08))
            }
            if capture.capturesMicrophone {
                audioLevelRow(.microphone, compact: compact)
            }
            if !capture.capturesSystemAudio && !capture.capturesMicrophone {
                Text("当前未启用音频源，录制成片不含声音。")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.52))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text("削波阈值 0.99，接近削波阈值 0.89，连续 5 秒低于 −66 dBFS 判定为无信号。静音只作用于录制开始时已启用的音轨。")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(compact ? 13 : 18)
        .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: compact ? 15 : 18, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))
    }

    private func audioLevelRow(_ kind: AudioTrackKind, compact: Bool) -> some View {
        let reading = capture.audioLevels.reading(for: kind)
        let muted = kind == .system ? capture.systemAudioMuted : capture.microphoneAudioMuted
        let configured = kind == .system ? capture.capturesSystemAudio : capture.capturesMicrophone
        return HStack(spacing: compact ? 8 : 11) {
            Label(kind.title, systemImage: kind == .system ? "speaker.wave.2.fill" : "mic.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(muted ? Color.orange : (configured ? Color.white : Color.white.opacity(0.4)))
                .frame(width: compact ? 76 : 88, alignment: .leading)

            audioPeakMeter(peak: muted ? 0 : reading.peak, compact: compact)

            Text(audioDecibelText(reading.peak, muted: muted))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.72))
                .frame(width: compact ? 64 : 74, alignment: .trailing)

            Text(audioStatusText(reading, muted: muted, configured: configured))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(audioStatusColor(reading, muted: muted, configured: configured))
                .lineLimit(1)
                .frame(width: compact ? 94 : 112, alignment: .leading)

            Spacer(minLength: 0)

            if capture.isRecording && configured {
                Button {
                    capture.setAudioMuted(kind, !muted)
                } label: {
                    Label(muted ? "解除静音" : "静音", systemImage: muted ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(muted ? .orange : .secondary)
                .controlSize(.small)
                .disabled(capture.isBusy)
                .help(muted ? "解除\(kind.title)静音" : "仅静音\(kind.title)，不新建音轨")
            }
        }
    }

    private func audioPeakMeter(peak: Float, compact: Bool) -> some View {
        let segmentCount = compact ? 18 : 24
        let filled = audioMeterFillCount(peak, segmentCount: segmentCount)
        return HStack(spacing: 2) {
            ForEach(0..<segmentCount, id: \.self) { index in
                Capsule()
                    .fill(index < filled ? audioMeterColor(index: index, count: segmentCount) : Color.white.opacity(0.11))
                    .frame(height: 8)
            }
        }
        .frame(width: compact ? 120 : 170)
        .accessibilityLabel("峰值电平")
    }

    private func audioMeterFillCount(_ peak: Float, segmentCount: Int) -> Int {
        guard peak > 0.000_1 else { return 0 }
        let db = 20 * log10(max(peak, 0.000_001))
        let normalized = min(1, max(0, (db + 60) / 60))
        return max(1, Int(ceil(normalized * Float(segmentCount))))
    }

    private func audioMeterColor(index: Int, count: Int) -> Color {
        let ratio = Double(index) / Double(max(1, count - 1))
        if ratio >= 0.87 { return Color(red: 1, green: 0.24, blue: 0.24) }
        if ratio >= 0.68 { return Color(red: 1, green: 0.67, blue: 0.18) }
        return Color(red: 0.22, green: 0.84, blue: 0.48)
    }

    private func audioDecibelText(_ peak: Float, muted: Bool) -> String {
        guard !muted, peak > 0.000_1 else { return "−∞ dBFS" }
        return String(format: "%.1f dBFS", 20 * log10(peak))
    }

    private func audioStatusText(_ reading: AudioLevelReading, muted: Bool, configured: Bool) -> String {
        if !configured { return "未启用" }
        if muted || reading.isMuted { return "已静音" }
        if !capture.isRecording { return "待开始" }
        if capture.isPaused { return "已暂停 · 冻结" }
        if reading.isClipping { return "削波" }
        if reading.isNearClipping { return "接近削波" }
        if reading.isNoSignal { return "超过 5 秒无信号" }
        return "信号正常"
    }

    private func audioStatusColor(_ reading: AudioLevelReading, muted: Bool, configured: Bool) -> Color {
        if !configured { return .white.opacity(0.38) }
        if muted || reading.isMuted { return .orange }
        if !capture.isRecording { return .white.opacity(0.48) }
        if capture.isPaused { return Color(red: 0.42, green: 0.66, blue: 1) }
        if reading.isClipping { return Color(red: 1, green: 0.28, blue: 0.28) }
        if reading.isNearClipping || reading.isNoSignal { return .orange }
        return Color(red: 0.3, green: 0.86, blue: 0.52)
    }

    private func settingRow<Accessory: View>(icon: String, title: String, detail: String, @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accent)
                .frame(width: 28, height: 28)
                .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            accessory()
        }
    }

    private func actionArea(compact: Bool) -> some View {
        VStack(spacing: compact ? 8 : 10) {
            HStack(spacing: compact ? 9 : 12) {
                Button {
                    capture.toggleRecording()
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: capture.isRecording ? "stop.fill" : "record.circle")
                        Text(capture.isRecording ? "停止并保存" : (capture.sourceKind == .audioOnly ? "开始录音" : "开始录制"))
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, compact ? 9 : 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(capture.isRecording ? .red : accent)
                .controlSize(.large)
                .disabled(capture.isBusy)
                .keyboardShortcut(.return, modifiers: [.command])

                if capture.isRecording {
                    Button {
                        capture.togglePause()
                    } label: {
                        Label(capture.isPaused ? "继续" : "暂停", systemImage: capture.isPaused ? "play.fill" : "pause.fill")
                            .padding(.vertical, compact ? 9 : 12)
                            .padding(.horizontal, 10)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(capture.isBusy)
                }

                if capture.isRecording && capture.sourceKind == .audioOnly {
                    Button {
                        capture.addAudioBookmark()
                    } label: {
                        Label("记重点", systemImage: "bookmark.fill")
                            .padding(.vertical, compact ? 9 : 12)
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(capture.isBusy || capture.isPaused)
                }

                if capture.isRecording && (capture.sourceKind == .mainDisplay || capture.sourceKind == .region) {
                    Button {
                        ScreenAnnotationController.shared.begin()
                    } label: {
                        Label("屏幕标注", systemImage: "pencil.tip.crop.circle")
                            .padding(.vertical, compact ? 9 : 12)
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        cameraPiP.toggle()
                    } label: {
                        Label(cameraPiP.isPresented ? "关闭画中画" : "摄像头画中画", systemImage: cameraPiP.isPresented ? "video.slash.fill" : "person.crop.rectangle")
                            .padding(.vertical, compact ? 9 : 12)
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(capture.isBusy)
                }

                if !capture.recentRecordings.isEmpty {
                    Button {
                        showLibrary = true
                    } label: {
                        Label("作品库", systemImage: "film.stack")
                            .padding(.vertical, compact ? 9 : 12)
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Menu {
                        ForEach(capture.recentRecordings, id: \.self) { url in
                            Button(url.lastPathComponent) { capture.openRecentRecording(url) }
                        }
                    } label: {
                        Label("最近作品", systemImage: "clock.arrow.circlepath")
                            .padding(.vertical, compact ? 9 : 12)
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }

                if capture.lastOutputURL != nil {
                    Button {
                        capture.revealLastRecording()
                    } label: {
                        Label("显示成片", systemImage: "folder")
                            .padding(.vertical, compact ? 9 : 12)
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }

            if capture.isRecording && capture.sourceKind == .audioOnly {
                HStack(spacing: 12) {
                    if let remaining = capture.autoStopRemaining {
                        Label(String(format: "自动停止 %02d:%02d", Int(remaining) / 60, Int(remaining) % 60), systemImage: "timer")
                    }
                    if !capture.audioBookmarks.isEmpty {
                        Label("已记 \(capture.audioBookmarks.count) 个重点", systemImage: "bookmark.fill")
                    }
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.66))
                .padding(.horizontal, 4)
            }

            if capture.isRecording && capture.sourceKind != .window && !cameraPiP.statusMessage.isEmpty {
                Text(cameraPiP.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.66))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
        }
        .sheet(isPresented: $showLibrary) {
            RecordingLibraryView().environmentObject(capture)
        }
    }

    private func scopeNote(compact: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle")
                .foregroundStyle(.white.opacity(0.55))
            Text("全局快捷键：\(AppShortcut.toggleRecording.displayName) 开始/停止，\(AppShortcut.togglePause.displayName) 暂停/继续，\(AppShortcut.addBookmark.displayName) 纯音频记重点。当前版本覆盖双路实时电平与削波/无信号提示、录制中音轨静音、画面与纯音频录制、屏幕标注、摄像头画中画、音频书签与自动停止、作品库、离线字幕纪要、隐私打码与智能粗剪；游戏闪回、在线同步等高级模块仍持续核对。")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
    }

    private func formattedDuration(from start: Date, to end: Date) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
    }

    private func labeledNumber(_ title: String, value: Binding<Int>) -> some View {
        HStack(spacing: 3) {
            Text(title).font(.caption2).foregroundStyle(.white.opacity(0.55))
            TextField("", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 44)
        }
    }
}
