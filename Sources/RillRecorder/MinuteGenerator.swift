import Foundation

struct SubtitleCue {
    let startMilliseconds: Int
    let endMilliseconds: Int
    let text: String
}

enum MinuteGenerator {
    static func generate(fromSRT srt: String, sourceName: String) -> String {
        let cues = parseSRT(srt).filter { !$0.text.isEmpty }
        guard !cues.isEmpty else {
            return "# 会议纪要\n\n未能从字幕中提取有效内容。\n"
        }

        let fullText = cues.map(\.text).joined(separator: " ")
        let sentences = splitSentences(fullText)
        let keywordScores = keywordScores(in: fullText)
        let ranked = sentences.enumerated().sorted { lhs, rhs in
            sentenceScore(lhs.element, index: lhs.offset, total: sentences.count, keywords: keywordScores) >
                sentenceScore(rhs.element, index: rhs.offset, total: sentences.count, keywords: keywordScores)
        }

        let overview = ranked.prefix(min(5, ranked.count)).map(\.element)
        let actions = unique(sentences.filter { containsAny($0, markers: actionMarkers) })
        let decisions = unique(sentences.filter { containsAny($0, markers: decisionMarkers) })
        let chapters = makeChapters(cues: cues, keywordScores: keywordScores)

        var lines: [String] = []
        lines.append("# 会议纪要")
        lines.append("")
        lines.append("> 来源：\(sourceName)")
        lines.append("> 生成方式：本机离线提取式纪要，未上传内容，未调用云端模型。")
        lines.append("")
        lines.append("## 内容概览")
        if overview.isEmpty {
            lines.append("- 字幕内容较少，暂无自动概览。")
        } else {
            overview.forEach { lines.append("- \(cleanBullet($0))") }
        }
        lines.append("")
        lines.append("## 时间轴章节")
        for chapter in chapters {
            lines.append("### \(timeLabel(chapter.startMilliseconds)) \(chapter.title)")
            lines.append("")
            lines.append(cleanBullet(chapter.body))
            lines.append("")
        }
        lines.append("## 待办与跟进")
        if actions.isEmpty {
            lines.append("- 字幕中未识别到明确的待办句式，请人工复核。")
        } else {
            actions.prefix(12).forEach { lines.append("- [ ] \(cleanBullet($0))") }
        }
        lines.append("")
        lines.append("## 已识别结论与问题")
        if decisions.isEmpty {
            lines.append("- 字幕中未识别到明确的结论或风险句式，请人工复核。")
        } else {
            decisions.prefix(12).forEach { lines.append("- \(cleanBullet($0))") }
        }
        lines.append("")
        lines.append("## 字幕信息")
        lines.append("- 字幕片段：\(cues.count) 条")
        lines.append("- 覆盖时长：\(timeLabel(cues.last?.endMilliseconds ?? 0))")
        lines.append("")
        return lines.joined(separator: "\n")
    }

    static func parseSRT(_ srt: String) -> [SubtitleCue] {
        let normalized = srt.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        for block in blocks {
            let lines = block.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }), timingIndex + 1 < lines.count else { continue }
            let timingParts = lines[timingIndex].components(separatedBy: "-->")
            guard timingParts.count == 2,
                  let start = parseTime(timingParts[0]),
                  let end = parseTime(timingParts[1]) else { continue }
            let text = lines[(timingIndex + 1)...].joined(separator: " ")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            cues.append(SubtitleCue(startMilliseconds: start, endMilliseconds: end, text: text))
        }
        return cues
    }

    private static let actionMarkers = ["需要", "应该", "负责", "完成", "下一步", "行动", "安排", "跟进", "落实", "确认", "截止", "todo", "action", "need to", "should", "follow up"]
    private static let decisionMarkers = ["决定", "确定", "结论", "同意", "方案", "风险", "问题", "阻塞", "确认", "decide", "decision", "risk", "issue", "blocked"]
    private static let stopWords: Set<String> = ["我们", "你们", "他们", "这个", "那个", "然后", "就是", "可以", "一个", "以及", "如果", "因为", "所以", "但是", "进行", "需要", "应该", "现在", "今天", "大家", "没有问题", "对", "嗯", "啊", "的", "了", "是", "在", "和", "就", "也", "要", "会", "把", "被", "与", "及", "the", "and", "that", "this", "with", "for", "you", "are", "have", "will", "from"]

    private static func splitSentences(_ text: String) -> [String] {
        let pattern = #"[^。！？!?；;\n]+[。！？!?；;]?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [text] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let swiftRange = Range(match.range, in: text) else { return nil }
            let value = String(text[swiftRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.count >= 6 ? value : nil
        }
    }

    private static func keywordScores(in text: String) -> [String: Int] {
        var counts: [String: Int] = [:]
        let latinTokens = text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
        for token in latinTokens where token.count >= 3 && !stopWords.contains(token) {
            counts[token, default: 0] += 2
        }
        let chineseRuns = text.components(separatedBy: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789").union(.punctuationCharacters).union(.whitespacesAndNewlines))
        for run in chineseRuns where run.count >= 2 {
            let chars = Array(run)
            if chars.count == 2 {
                let token = String(chars)
                if !stopWords.contains(token) { counts[token, default: 0] += 1 }
            } else {
                for index in 0..<(chars.count - 1) {
                    let token = String(chars[index...index + 1])
                    if !stopWords.contains(token) { counts[token, default: 0] += 1 }
                }
            }
        }
        return counts
    }

    private static func sentenceScore(_ sentence: String, index: Int, total: Int, keywords: [String: Int]) -> Double {
        let lowered = sentence.lowercased()
        var score = Double(min(sentence.count, 120)) / 80.0
        if lowerContains(sentence, any: actionMarkers + decisionMarkers) { score += 3.5 }
        if index < max(2, total / 10) { score += 1.5 }
        for (keyword, count) in keywords where count > 1 && lowered.contains(keyword.lowercased()) {
            score += Double(min(count, 8)) * 0.12
        }
        return score
    }

    private static func makeChapters(cues: [SubtitleCue], keywordScores: [String: Int]) -> [(startMilliseconds: Int, title: String, body: String)] {
        guard !cues.isEmpty else { return [] }
        let targetChapters = max(1, min(12, Int(ceil(Double(cues.last!.endMilliseconds) / 120_000.0))))
        let cuesPerChapter = max(3, Int(ceil(Double(cues.count) / Double(targetChapters))))
        var chapters: [(Int, String, String)] = []
        var index = 0
        while index < cues.count {
            let slice = Array(cues[index..<min(index + cuesPerChapter, cues.count)])
            let body = slice.map(\.text).joined(separator: " ")
            let topWords = keywordScores.filter { body.lowercased().contains($0.key.lowercased()) && $0.value > 1 }
                .sorted { $0.value == $1.value ? $0.key.count > $1.key.count : $0.value > $1.value }
                .prefix(3)
                .map(\.key)
            let title = topWords.isEmpty ? "内容片段 \(chapters.count + 1)" : topWords.joined(separator: " / ")
            chapters.append((slice.first?.startMilliseconds ?? 0, title, body))
            index += cuesPerChapter
        }
        return chapters.map { (startMilliseconds: $0.0, title: $0.1, body: $0.2) }
    }

    private static func parseTime(_ raw: String) -> Int? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.components(separatedBy: ":")
        guard parts.count == 3, let hours = Int(parts[0]), let minutes = Int(parts[1]) else { return nil }
        let secondsPart = parts[2].replacingOccurrences(of: ",", with: ".")
        guard let seconds = Double(secondsPart) else { return nil }
        return hours * 3_600_000 + minutes * 60_000 + Int((seconds * 1_000).rounded())
    }

    private static func timeLabel(_ milliseconds: Int) -> String {
        let totalSeconds = max(0, milliseconds / 1_000)
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        return hours > 0 ? String(format: "%02d:%02d:%02d", hours, minutes, seconds) : String(format: "%02d:%02d", minutes, seconds)
    }

    private static func containsAny(_ text: String, markers: [String]) -> Bool { lowerContains(text, any: markers) }

    private static func lowerContains(_ text: String, any markers: [String]) -> Bool {
        let lowered = text.lowercased()
        return markers.contains { lowered.contains($0.lowercased()) }
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func cleanBullet(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    }
}
