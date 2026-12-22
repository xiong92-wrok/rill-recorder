import Foundation

enum LocalLLMError: LocalizedError {
    case engineMissing
    case modelMissing
    case launch(String)
    case failure(String)

    var errorDescription: String? {
        switch self {
        case .engineMissing: return "应用内缺少本地大模型引擎。"
        case .modelMissing: return "应用内缺少 Qwen 本地模型。"
        case .launch(let detail): return "无法启动本地大模型：\(detail)"
        case .failure(let detail): return "本地大模型生成失败：\(detail)"
        }
    }
}

enum LocalLLMRunner {
    @MainActor
    static func refineMinutes(extractiveMinutes: String, transcript: String) async throws -> String {
        let engineURL = try bundledEngineURL()
        let modelURL = try bundledModelURL()
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RillRecorder-LLM-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let outputURL = tempDirectory.appendingPathComponent("response.txt")
        let errorURL = tempDirectory.appendingPathComponent("llama.log")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        FileManager.default.createFile(atPath: errorURL.path, contents: nil)

        let compactMinutes = String(extractiveMinutes.prefix(3_200))
        let compactTranscript = String(transcript.prefix(2_400))
        let prompt = """
        以下是从录制内容中离线提取的底稿和转录片段：
        \(compactMinutes)

        转录片段：
        \(compactTranscript)

        现在请重新整理上面的材料。只使用给出的内容，禁止补写人名、日期、结论或任务。请严格按下面四段输出，不要重复底稿原有标题：
        会议概览：用一至两句说明讨论主题。
        已明确的决定：只列材料中明确出现的决定，没有就写“无”。
        待办事项：每项单独一行，尽量写出主体、动作、时间，缺失项写“待确认”。
        需要复核：列出转录不清或信息不完整之处，没有就写“无”。
        总长度不超过 350 个汉字。
        """

        let process = Process()
        process.executableURL = engineURL
        process.arguments = [
            "-m", modelURL.path,
            "-cnv", "-st",
            "-sys", "你是严谨的中文会议纪要整理助手。只依据输入，不编造事实。",
            "-p", prompt,
            "-n", "360",
            "--temp", "0.15",
            "-c", "4096",
            "--no-display-prompt",
            "-t", String(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount)))
        ]
        process.currentDirectoryURL = tempDirectory
        let outputHandle = try FileHandle(forWritingTo: outputURL)
        let errorHandle = try FileHandle(forWritingTo: errorURL)
        process.standardOutput = outputHandle
        process.standardError = errorHandle

        do {
            try process.run()
        } catch {
            try? outputHandle.close()
            try? errorHandle.close()
            throw LocalLLMError.launch(error.localizedDescription)
        }
        await withCheckedContinuation { continuation in
            process.terminationHandler = { _ in continuation.resume() }
        }
        try? outputHandle.close()
        try? errorHandle.close()

        guard process.terminationStatus == 0 else {
            let log = (try? String(contentsOf: errorURL, encoding: .utf8)) ?? ""
            throw LocalLLMError.failure(String(log.suffix(1_200)))
        }
        var response = (try String(contentsOf: outputURL, encoding: .utf8))
            .replacingOccurrences(of: "[end of text]", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if response.isEmpty { throw LocalLLMError.failure("模型没有返回任何文本。") }
        return response
    }

    static func bundledEngineURL() throws -> URL {
        let nextToMain = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("llama-completion")
        if let nextToMain, FileManager.default.isExecutableFile(atPath: nextToMain.path) { return nextToMain }
        throw LocalLLMError.engineMissing
    }

    static func bundledModelURL() throws -> URL {
        if let model = Bundle.main.url(forResource: "Qwen2.5-1.5B-Instruct-Q4_K_M", withExtension: "gguf", subdirectory: "Models") { return model }
        if let resources = Bundle.main.resourceURL {
            let model = resources.appendingPathComponent("Models/Qwen2.5-1.5B-Instruct-Q4_K_M.gguf")
            if FileManager.default.fileExists(atPath: model.path) { return model }
        }
        throw LocalLLMError.modelMissing
    }
}
