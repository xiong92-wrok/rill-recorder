import Foundation

enum WhisperError: LocalizedError {
    case bundledEngineMissing
    case bundledModelMissing
    case bundledVADModelMissing
    case processLaunch(String)
    case failure(String)
    case missingOutput

    var errorDescription: String? {
        switch self {
        case .bundledEngineMissing: return "应用内缺少 Whisper 离线引擎。"
        case .bundledModelMissing: return "应用内缺少 Whisper 多语言模型。"
        case .bundledVADModelMissing: return "应用内缺少离线语音活动检测模型。"
        case .processLaunch(let detail): return "无法启动离线语音引擎：\(detail)"
        case .failure(let detail): return "离线语音识别失败：\(detail)"
        case .missingOutput: return "离线语音引擎结束，但没有生成字幕文件。"
        }
    }
}

enum WhisperRunner {
    @MainActor
    static func transcribe(
        waveURL: URL,
        outputBaseURL: URL,
        language: String,
        progress: @escaping @MainActor (Double, String) -> Void
    ) async throws -> (srt: String, text: String) {
        let engineURL = try bundledEngineURL()
        let modelURL = try bundledModelURL()
        let vadModelURL = try bundledVADModelURL()
        let logURL = URL(fileURLWithPath: outputBaseURL.path + ".log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: logURL)

        let process = Process()
        process.executableURL = engineURL
        process.arguments = [
            "-m", modelURL.path,
            "-f", waveURL.path,
            "-l", language,
            "--vad",
            "-vm", vadModelURL.path,
            "-vt", "0.5",
            "-osrt",
            "-otxt",
            "-of", outputBaseURL.path,
            "-pp",
            "-t", String(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount)))
        ]
        process.currentDirectoryURL = waveURL.deletingLastPathComponent()
        process.standardOutput = logHandle
        process.standardError = logHandle

        do {
            try process.run()
        } catch {
            try? logHandle.close()
            throw WhisperError.processLaunch(error.localizedDescription)
        }

        let monitor = Task { @MainActor in
            while process.isRunning && !Task.isCancelled {
                if let content = try? String(contentsOf: logURL, encoding: .utf8) {
                    let value = parseProgress(from: content)
                    progress(value, "正在本机识别语音，已完成约 \(Int(value * 100))%")
                }
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
        }

        await withCheckedContinuation { continuation in
            process.terminationHandler = { _ in continuation.resume() }
        }
        monitor.cancel()
        try? logHandle.close()

        guard process.terminationStatus == 0 else {
            let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            throw WhisperError.failure(String(log.suffix(1_500)))
        }

        let srtURL = URL(fileURLWithPath: outputBaseURL.path + ".srt")
        guard FileManager.default.fileExists(atPath: srtURL.path) else { throw WhisperError.missingOutput }
        let srt = try String(contentsOf: srtURL, encoding: .utf8)
        let textURL = URL(fileURLWithPath: outputBaseURL.path + ".txt")
        let text = (try? String(contentsOf: textURL, encoding: .utf8)) ?? ""
        progress(1.0, "本机语音识别完成")
        return (srt, text)
    }

    static func bundledEngineURL() throws -> URL {
        let nextToMain = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("whisper-cli")
        if let nextToMain, FileManager.default.isExecutableFile(atPath: nextToMain.path) { return nextToMain }
        let resource = Bundle.main.url(forResource: "whisper-cli", withExtension: nil)
        if let resource, FileManager.default.isExecutableFile(atPath: resource.path) { return resource }
        throw WhisperError.bundledEngineMissing
    }

    static func bundledModelURL() throws -> URL {
        if let model = Bundle.main.url(forResource: "ggml-small-q5_1", withExtension: "bin", subdirectory: "Models") { return model }
        if let model = Bundle.main.url(forResource: "ggml-small-q5_1", withExtension: "bin") { return model }
        if let resources = Bundle.main.resourceURL {
            let model = resources.appendingPathComponent("Models/ggml-small-q5_1.bin")
            if FileManager.default.fileExists(atPath: model.path) { return model }
        }
        throw WhisperError.bundledModelMissing
    }

    static func bundledVADModelURL() throws -> URL {
        let fileName = "ggml-silero-v6.2.0.bin"
        if let model = Bundle.main.url(forResource: "ggml-silero-v6.2.0", withExtension: "bin", subdirectory: "Models") { return model }
        if let model = Bundle.main.url(forResource: "ggml-silero-v6.2.0", withExtension: "bin") { return model }
        if let resources = Bundle.main.resourceURL {
            let model = resources.appendingPathComponent("Models/\(fileName)")
            if FileManager.default.fileExists(atPath: model.path) { return model }
        }
        throw WhisperError.bundledVADModelMissing
    }

    private static func parseProgress(from log: String) -> Double {
        let pattern = #"progress\s*=\s*([0-9]{1,3})%"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return 0.05 }
        let tail = String(log.suffix(16_000))
        let matches = regex.matches(in: tail, range: NSRange(tail.startIndex..., in: tail))
        guard let last = matches.last, last.numberOfRanges == 2, let range = Range(last.range(at: 1), in: tail),
              let percent = Double(tail[range]) else { return 0.05 }
        return max(0.01, min(0.99, percent / 100.0))
    }
}
