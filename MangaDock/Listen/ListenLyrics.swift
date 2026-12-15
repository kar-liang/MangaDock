import Foundation
import SwiftUI

/// 字幕（歌词页）：Yuan 给部分有声书做了本地字幕，放进书文件夹后
/// ABS 会把它们列进 item 的 libraryFiles，这里按当前音频文件匹配、
/// 下载、解析成带时间轴的行，播放时同步高亮。
/// 支持 SRT / LRC / VTT / ASS / 纯文本；音频标签内嵌歌词作兜底。

/// 逐字时间（相对行开始，秒）：ASS 的 \k 卡拉OK标记、VTT/LRC 的
/// 内联时间戳带真实逐字时间；没有时逐字进度按行时长估算推进。
struct LyricWord: Equatable {
    var start: Double
    var text: String
}

struct LyricLine: Equatable, Identifiable {
    var time: Double?
    var text: String
    var words: [LyricWord]?
    var index: Int = 0
    var id: Int { index }
}

enum LyricTimeBasis: Equatable {
    /// 时间轴以当前音频文件为原点（多文件书的单章字幕）
    case trackLocal(startOffset: Double)
    /// 时间轴是整本书的（单文件书 / 全书一份字幕）
    case global

    func globalTime(for lineTime: Double) -> Double {
        switch self {
        case .trackLocal(let start): return start + lineTime
        case .global: return lineTime
        }
    }
}

struct LoadedLyrics: Equatable {
    var lines: [LyricLine]
    var basis: LyricTimeBasis
    var sourceName: String

    var timed: Bool { lines.contains { $0.time != nil } }

    /// 当前应高亮的行（最后一个时间 ≤ 播放位置的行），无则 nil
    func currentLineIndex(atGlobalPosition position: Double) -> Int? {
        var result: Int?
        for (offset, line) in lines.enumerated() {
            guard let time = line.time else { continue }
            if basis.globalTime(for: time) <= position + 0.2 {
                result = offset
            } else {
                break
            }
        }
        return result
    }

    var isTimed: Bool { timed }

    func currentLineIndex(at position: Double) -> Int? {
        currentLineIndex(atGlobalPosition: position)
    }

    func globalTime(of line: LyricLine) -> Double {
        basis.globalTime(for: line.time ?? 0)
    }

    func estimatedDuration(of line: LyricLine) -> Double {
        ListenLyricWordProgress.estimatedDuration(
            text: line.text, rate: calibratedCharsPerSecond)
    }

    /// 用字幕自身的句距校准朗读速度：相邻句间隔除以字数即该句语速，
    /// 取中位数抗停顿干扰。样本太少时退回默认 4.2 字/秒
    var calibratedCharsPerSecond: Double {
        var samples: [Double] = []
        for index in lines.indices.dropLast() {
            guard let start = lines[index].time,
                  let next = lines[index + 1].time else { continue }
            let gap = next - start
            let chars = lines[index].text.count
            guard chars >= 4, gap >= 0.5, gap <= 15 else { continue }
            samples.append(Double(chars) / gap)
        }
        guard samples.count >= 5 else { return 4.2 }
        let sorted = samples.sorted()
        return min(max(sorted[sorted.count / 2], 2.5), 8)
    }

    /// 间奏：相邻行间隔明显超过朗读时长（停顿/环境音）时，
    /// 两行之间插一行三点，播放进入间奏后三点逐个点亮
    func hasInterlude(after line: LyricLine) -> Bool {
        guard let start = line.time,
              lines.indices.contains(line.index + 1),
              let nextStart = lines[line.index + 1].time else { return false }
        return nextStart - start > estimatedDuration(of: line) + 4
    }

    func interludeStart(after line: LyricLine) -> Double {
        globalTime(of: line) + estimatedDuration(of: line) + 1
    }

    func activeInterludeIndex(at position: Double) -> Int? {
        var result: Int?
        for line in lines where hasInterlude(after: line) {
            let nextGlobal = globalTime(of: lines[line.index + 1])
            if position >= interludeStart(after: line), position < nextGlobal {
                result = line.index
            }
        }
        return result
    }

    func interludeProgress(after line: LyricLine, at position: Double) -> Double {
        let start = interludeStart(after: line)
        let end = globalTime(of: lines[line.index + 1])
        guard end > start else { return 1 }
        return min(max((position - start) / (end - start), 0), 1)
    }
}

// MARK: - 解析

enum ListenLyricsParser {

    static let subtitleExtensions: Set<String> = ["srt", "lrc", "vtt", "ass", "ssa", "txt"]

    static func parse(text: String, ext: String) -> [LyricLine] {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lowered = ext.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let lines: [LyricLine]
        switch lowered {
        case "srt", "vtt":
            lines = parseCues(text)
        case "lrc":
            lines = parseLRC(text)
        case "ass", "ssa":
            lines = parseASS(text)
        default:
            // 按内容嗅探：有 --> 是字幕块，有 [mm:ss] 是 LRC，其余当纯文本
            if text.contains("-->") {
                lines = parseCues(text)
            } else if text.range(of: #"\[\d{1,2}:\d{2}"#, options: .regularExpression) != nil {
                lines = parseLRC(text)
            } else {
                lines = parsePlain(text)
            }
        }
        return finalize(lines)
    }

    private static func finalize(_ lines: [LyricLine]) -> [LyricLine] {
        var result = lines.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        if result.contains(where: { $0.time != nil }) {
            result.sort { ($0.time ?? .infinity) < ($1.time ?? .infinity) }
        }
        for i in result.indices { result[i].index = i }
        return result
    }

    /// SRT / VTT：空行分块，块内找 --> 行取起始时间
    static func parseCues(_ text: String) -> [LyricLine] {
        var result: [LyricLine] = []
        let blocks = text.components(separatedBy: "\n\n")
        for block in blocks {
            let rows = block.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard let arrowIndex = rows.firstIndex(where: { $0.contains("-->") }) else { continue }
            let startText = rows[arrowIndex]
                .components(separatedBy: "-->").first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let start = parseTimestamp(startText) else { continue }
            let body = rows[(arrowIndex + 1)...]
                .joined(separator: " ")
            let extracted = extractInlineWords(body: body, lineStart: start)
            if !extracted.text.isEmpty {
                result.append(LyricLine(time: start, text: extracted.text,
                                        words: extracted.words))
            }
        }
        return result
    }

    static func parseLRC(_ text: String) -> [LyricLine] {
        var result: [LyricLine] = []
        var offsetSeconds = 0.0
        let tagPattern = #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#
        guard let regex = try? NSRegularExpression(pattern: tagPattern) else { return [] }
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.lowercased().hasPrefix("[offset:") {
                let value = line.dropFirst(8).dropLast()
                if let ms = Double(value) { offsetSeconds = ms / 1000 }
                continue
            }
            let nsLine = line as NSString
            let matches = regex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { continue }
            let lastMatch = matches[matches.count - 1]
            let bodyStart = lastMatch.range.location + lastMatch.range.length
            let body = nsLine.substring(from: bodyStart)
                .trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { continue }
            for match in matches {
                let minutes = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
                let seconds = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
                var fraction = 0.0
                if match.range(at: 3).location != NSNotFound {
                    let digits = nsLine.substring(with: match.range(at: 3))
                    fraction = (Double(digits) ?? 0) / pow(10, Double(digits.count))
                }
                // LRC 的 offset 正值表示歌词提前显示，故减去
                let time = minutes * 60 + seconds + fraction - offsetSeconds
                let extracted = extractInlineWords(body: body, lineStart: time)
                result.append(LyricLine(
                    time: max(0, time),
                    text: extracted.text.isEmpty ? body : extracted.text,
                    words: extracted.words))
            }
        }
        return result
    }

    static func parseASS(_ text: String) -> [LyricLine] {
        var result: [LyricLine] = []
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("Dialogue:") else { continue }
            let fields = line.dropFirst("Dialogue:".count)
                .components(separatedBy: ",")
            guard fields.count >= 10, let start = parseTimestamp(fields[1]) else { continue }
            let body = fields[9...].joined(separator: ",")
            let extracted = extractASSWords(body: body)
            if !extracted.text.isEmpty {
                result.append(LyricLine(time: start, text: extracted.text,
                                        words: extracted.words))
            }
        }
        return result
    }

    static func parsePlain(_ text: String) -> [LyricLine] {
        text.components(separatedBy: "\n").map {
            LyricLine(time: nil, text: $0.trimmingCharacters(in: .whitespaces))
        }
    }

    /// "H:MM:SS,mmm" / "MM:SS.mmm" / "H:MM:SS.mmm"
    static func parseTimestamp(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.replacingOccurrences(of: ",", with: ".")
            .components(separatedBy: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let numbers = parts.compactMap { Double($0) }
        guard numbers.count == parts.count else { return nil }
        if numbers.count == 3 {
            return numbers[0] * 3600 + numbers[1] * 60 + numbers[2]
        }
        return numbers[0] * 60 + numbers[1]
    }

    private static func stripTags(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(
            of: #"<[^>]+>"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(
            of: #"\{[^}]+\}"#, with: "", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// 去标签但不裁剪两端空白：逐字片段之间的空格要保留，
    /// 否则英文词会粘连、字符对齐也会错位
    private static func cleanSegment(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(
            of: #"<[^>]+>"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(
            of: #"\{[^}]+\}"#, with: "", options: .regularExpression)
        return result
    }

    private static func cleanASSText(_ text: String) -> String {
        cleanSegment(text)
            .replacingOccurrences(of: "\\N", with: " ")
            .replacingOccurrences(of: "\\n", with: " ")
            .replacingOccurrences(of: "\\h", with: " ")
    }

    /// 逐字片段归一：裁首尾空白、去空段、开始时间单调不减
    private static func normalizeWords(_ words: [LyricWord]) -> [LyricWord] {
        var result = words.filter { !$0.text.isEmpty }
        guard !result.isEmpty else { return [] }
        result[0].text = String(result[0].text.drop(while: \.isWhitespace))
        let lastIndex = result.count - 1
        result[lastIndex].text = String(
            result[lastIndex].text.reversed()
                .drop(while: \.isWhitespace).reversed())
        result = result.filter { !$0.text.isEmpty }
        var last = 0.0
        for i in result.indices {
            result[i].start = max(result[i].start, last)
            last = result[i].start
        }
        return result
    }

    /// VTT / 增强 LRC 的内联逐字时间戳：`词 <00:00:01.500>词`。
    /// 返回去标签文本与逐字时间（相对行开始）；无逐字标签时 words 为 nil
    static func extractInlineWords(body: String, lineStart: Double)
        -> (text: String, words: [LyricWord]?) {
        let pattern = #"<(\d{1,2}:\d{2}(?::\d{2})?[.:]\d{1,3})>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return (stripTags(body), nil)
        }
        let ns = body as NSString
        let matches = regex.matches(
            in: body, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (stripTags(body), nil) }
        var words: [LyricWord] = []
        var cursor = 0
        var currentStart = 0.0
        for match in matches {
            let segment = ns.substring(with: NSRange(
                location: cursor, length: match.range.location - cursor))
            let cleaned = cleanSegment(segment)
            if !cleaned.isEmpty {
                words.append(LyricWord(start: currentStart, text: cleaned))
            }
            if let t = parseTimestamp(ns.substring(with: match.range(at: 1))) {
                currentStart = max(0, t - lineStart)
            }
            cursor = match.range.location + match.range.length
        }
        let tail = cleanSegment(ns.substring(from: cursor))
        if !tail.isEmpty {
            words.append(LyricWord(start: currentStart, text: tail))
        }
        let normalized = normalizeWords(words)
        let text = normalized.map(\.text).joined()
        return (text, normalized.count >= 2 ? normalized : nil)
    }

    /// ASS 卡拉OK标记 {\k50}：数字是该段时长（厘秒），段首即词开始
    static func extractASSWords(body: String)
        -> (text: String, words: [LyricWord]?) {
        let fallback = cleanASSText(stripTags(body))
            .trimmingCharacters(in: .whitespaces)
        guard let regex = try? NSRegularExpression(pattern: #"\{([^}]*)\}"#)
        else { return (fallback, nil) }
        let ns = body as NSString
        let matches = regex.matches(
            in: body, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (fallback, nil) }
        var words: [LyricWord] = []
        var cursor = 0.0
        var pendingDuration: Double?
        var pendingText = ""
        var position = 0
        func flush() {
            let cleaned = cleanASSText(pendingText)
            if !cleaned.isEmpty {
                words.append(LyricWord(start: cursor, text: cleaned))
            }
            cursor += pendingDuration ?? 0
            pendingText = ""
        }
        for match in matches {
            pendingText += ns.substring(with: NSRange(
                location: position, length: match.range.location - position))
            let tag = ns.substring(with: match.range(at: 1))
            if let kRange = tag.range(
                of: #"\\k[fos]?(\d+)"#, options: .regularExpression) {
                flush()
                let digits = tag[kRange].filter(\.isNumber)
                pendingDuration = (Double(digits) ?? 0) / 100
            }
            position = match.range.location + match.range.length
        }
        pendingText += ns.substring(from: position)
        flush()
        let normalized = normalizeWords(words)
        let text = normalized.map(\.text).joined()
        return (text, normalized.count >= 2 ? normalized : nil)
    }

    /// 字幕文件编码不一：UTF-8 优先，中文老字幕常见 GBK，逐个试
    static func decodeText(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        let gb18030 = String.Encoding(rawValue:
            CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gb = String(data: data, encoding: gb18030) {
            return gb
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        return String(data: data, encoding: .isoLatin1)
    }
}

// MARK: - 逐字进度

/// 当前行逐字点亮（Apple Music 式辉光推进）：有真实逐字时间用它，
/// 没有就按行时长估算均分——句内节奏是估算的，但每句重新对齐，
/// 不会越走越偏。间奏判定与行时长共用同一套估算，保证逐字推进
/// 在间奏三点接管前收尾。
enum ListenLyricWordProgress {

    /// 朗读时长估算：默认约 4.2 字/秒，钳在 1.2–20 秒；
    /// rate 由字幕自身句距校准（见 LoadedLyrics.calibratedCharsPerSecond），
    /// 朗读者语速快慢不同时逐字推进才跟得上
    static func estimatedDuration(text: String, rate: Double = 4.2) -> Double {
        min(max(Double(text.count) / max(rate, 0.5), 1.2), 20)
    }

    /// 逐字推进的行时长：下一句来得早按句距收尾；句距长（停顿/间奏）
    /// 只推进估算时长的 1.3 倍，不把高亮拖过沉默段
    static func effectiveDuration(line: LyricLine, nextStart: Double?,
                                  rate: Double = 4.2) -> Double {
        let estimated = estimatedDuration(text: line.text, rate: rate)
        guard let start = line.time, let nextStart else { return estimated }
        let gap = max(nextStart - start, 0.1)
        return gap <= estimated ? gap : min(gap, estimated * 1.3)
    }

    /// 每字符点亮度（0...1），与 line.text 的 Character 顺序一一对应
    static func brightness(line: LyricLine, lineTime: Double,
                           duration: Double) -> [Double] {
        let chars = Array(line.text)
        guard !chars.isEmpty, duration > 0 else {
            return chars.map { _ in 1 }
        }
        let spans = charSpans(line: line, chars: chars, duration: duration)
        return spans.map { span in
            let length = max(span.end - span.start, 0.01)
            // 提前 30% 开始点亮，扫过时更顺滑、不生硬跳变
            let raw = (lineTime - span.start + length * 0.3) / length
            return min(max(raw, 0), 1)
        }
    }

    private static func charSpans(line: LyricLine, chars: [Character],
                                  duration: Double)
        -> [(start: Double, end: Double)] {
        if let words = line.words, !words.isEmpty {
            var spans: [(start: Double, end: Double)] = []
            for (i, word) in words.enumerated() {
                let end = i + 1 < words.count ? words[i + 1].start : duration
                let wordChars = Array(word.text)
                guard !wordChars.isEmpty, end > word.start else { continue }
                let step = (end - word.start) / Double(wordChars.count)
                for j in wordChars.indices {
                    spans.append((word.start + step * Double(j),
                                  word.start + step * Double(j + 1)))
                }
            }
            // 词文本拼接与行文本对不齐时退回均分，避免错位点亮
            if spans.count == chars.count { return spans }
        }
        let weights = chars.map { $0.isWhitespace ? 0.3 : 1.0 }
        let total = weights.reduce(0, +)
        var spans: [(start: Double, end: Double)] = []
        var cursor = 0.0
        for weight in weights {
            let length = duration * weight / total
            spans.append((cursor, cursor + length))
            cursor += length
        }
        return spans
    }
}

// MARK: - 字幕匹配

enum ListenLyricsResolver {

    enum Resolution: Equatable {
        case file(ABSBookDetail.LibraryFile, LyricTimeBasis)
        case embedded(String, LyricTimeBasis)
    }

    /// 给当前音频流找字幕：同名优先，其次按章号对位（字幕缺章也不会错位），
    /// 再次按自然排序对位；全书一份的按整本时间轴；
    /// 最后退到音频标签内嵌歌词。多份字幕对不上时宁可没有，也不显示别章的。
    static func resolve(detail: ABSBookDetail,
                        trackIndex: Int,
                        trackStartOffset: Double) -> Resolution? {
        let audioFiles = detail.media.audioFiles.sorted { $0.index < $1.index }
        let currentAudio = audioFiles.indices.contains(trackIndex)
            ? audioFiles[trackIndex] : nil
        let subtitles = detail.libraryFiles.filter {
            ListenLyricsParser.subtitleExtensions.contains(
                $0.ext.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")))
        }
        let localBasis = LyricTimeBasis.trackLocal(startOffset: trackStartOffset)

        if let currentAudio, !currentAudio.filename.isEmpty {
            let base = baseName(currentAudio.filename)
            let sameName = subtitles.filter { baseName($0.filename) == base }
            if let match = preferred(sameName) {
                return .file(match, localBasis)
            }
            // 章号对位：音频「01 - 第1章」配字幕「第1章.srt」也命中；
            // 某章缺字幕时不会把别章的字幕顶上来
            if let number = chapterNumber(in: currentAudio.filename) {
                let numbered = subtitles.filter { chapterNumber(in: $0.filename) == number }
                if let match = preferred(numbered) {
                    return .file(match, localBasis)
                }
            }
        }
        if subtitles.count > 1, subtitles.count == audioFiles.count,
           subtitles.indices.contains(trackIndex) {
            // 自然排序：「第2章」在「第10章」前，普通字符串排序会错位
            let sorted = subtitles.sorted { NaturalSort.less($0.filename, $1.filename) }
            return .file(sorted[trackIndex], localBasis)
        }
        if subtitles.count == 1, let only = subtitles.first {
            // 全书一份：单文件书天然整本；多文件书也按整本时间轴理解
            return .file(only, audioFiles.count <= 1 ? localBasis : .global)
        }
        if audioFiles.count <= 1, let match = preferred(subtitles) {
            // 单文件书配多份字幕（srt/lrc 并存等）：按格式优先级取一份
            return .file(match, localBasis)
        }
        if let currentAudio, let embedded = currentAudio.embeddedLyrics,
           !embedded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .embedded(embedded, localBasis)
        }
        return nil
    }

    private static func baseName(_ filename: String) -> String {
        let name = (filename as NSString).deletingPathExtension
        return name.lowercased().trimmingCharacters(in: .whitespaces)
    }

    /// 多份同章字幕并存时按格式优先级取：srt > lrc > vtt > ass/ssa > txt
    private static func preferred(_ files: [ABSBookDetail.LibraryFile]) -> ABSBookDetail.LibraryFile? {
        let priority = ["srt": 0, "lrc": 1, "vtt": 2, "ass": 3, "ssa": 3, "txt": 4]
        return files.sorted {
            let a = priority[$0.ext.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))] ?? 9
            let b = priority[$1.ext.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))] ?? 9
            if a != b { return a < b }
            return NaturalSort.less($0.filename, $1.filename)
        }.first
    }

    /// 从文件名提取章号：「第X章/集/话/回」优先（阿拉伯或中文数字），
    /// 没有则取第一组阿拉伯数字（通常是轨道序号）
    static func chapterNumber(in filename: String) -> Int? {
        let name = (filename as NSString).deletingPathExtension
        if let di = name.firstIndex(of: "第") {
            let rest = name[name.index(after: di)...]
            if let n = leadingNumber(rest) { return n }
        }
        var digits = ""
        for ch in name {
            if ch.isNumber, ch.isASCII {
                digits.append(ch)
            } else if !digits.isEmpty {
                break
            }
        }
        return digits.isEmpty ? nil : Int(digits)
    }

    private static func leadingNumber(_ s: Substring) -> Int? {
        var digits = ""
        var chinese = ""
        for ch in s {
            if ch.isNumber, ch.isASCII {
                if !chinese.isEmpty { break }
                digits.append(ch)
            } else if "零〇一二三四五六七八九十百千两".contains(ch) {
                if !digits.isEmpty { break }
                chinese.append(ch)
            } else {
                break
            }
        }
        if !digits.isEmpty { return Int(digits) }
        return chinese.isEmpty ? nil : chineseNumber(chinese)
    }

    /// 中文数字转整数，支持「十二」「一百零三」「两千」这类章号写法
    private static func chineseNumber(_ s: String) -> Int? {
        let digits: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "二": 2, "两": 2,
                                         "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        let units: [Character: Int] = ["十": 10, "百": 100, "千": 1000]
        var total = 0
        var pending = 0
        var seen = false
        for ch in s {
            if let d = digits[ch] {
                pending = d
                seen = true
            } else if let u = units[ch] {
                total += (pending == 0 ? 1 : pending) * u
                pending = 0
                seen = true
            } else {
                return nil
            }
        }
        return seen ? total + pending : nil
    }
}

// MARK: - 加载

@MainActor
final class ListenLyricsLoader: ObservableObject {
    @Published private(set) var lyrics: LoadedLyrics?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private var cache: [String: LoadedLyrics] = [:]
    private var loadKey = ""

    func load(bookId: String, accountId: String,
              trackIndex: Int, trackStartOffset: Double) async {
        let key = "\(bookId)|\(trackIndex)"
        loadKey = key
        if let cached = cache[key] {
            lyrics = cached
            errorMessage = nil
            return
        }
        lyrics = nil
        errorMessage = nil
        guard let account = ABSAccountStore.shared.accounts.first(where: { $0.id == accountId }),
              let client = ABSAccountStore.shared.client(for: account) else {
            errorMessage = "找不到当前服务器账号。"
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let detail = try await client.item(id: bookId)
            guard loadKey == key else { return }
            guard let resolution = ListenLyricsResolver.resolve(
                detail: detail, trackIndex: trackIndex,
                trackStartOffset: trackStartOffset) else {
                lyrics = nil
                return
            }
            switch resolution {
            case .file(let file, let basis):
                let data = try await client.fileData(itemId: bookId, ino: file.ino)
                guard loadKey == key else { return }
                guard let text = ListenLyricsParser.decodeText(data) else {
                    errorMessage = "字幕文件读不出来（编码不支持）。"
                    return
                }
                let loaded = LoadedLyrics(
                    lines: ListenLyricsParser.parse(text: text, ext: file.ext),
                    basis: basis, sourceName: file.filename)
                cache[key] = loaded
                lyrics = loaded
            case .embedded(let text, let basis):
                let loaded = LoadedLyrics(
                    lines: ListenLyricsParser.parse(text: text, ext: "lrc"),
                    basis: basis, sourceName: "音频内嵌歌词")
                cache[key] = loaded
                lyrics = loaded
            }
        } catch {
            guard loadKey == key else { return }
            errorMessage = error.localizedDescription
        }
    }
}

/// 字幕同步偏移（秒，正数 = 字幕延后显示）：字幕文件与音频版本
/// 对不齐（片头长短不同、压制差异）时逐章微调，按书+流序存本机
enum ListenLyricsOffsetStore {
    private static let key = "mangadock.listen.lyricOffsets"

    static func offset(bookId: String, trackIndex: Int) -> Double {
        let dict = UserDefaults.standard.dictionary(forKey: key)
            as? [String: Double] ?? [:]
        return dict["\(bookId)|\(trackIndex)"] ?? 0
    }

    static func setOffset(_ value: Double, bookId: String, trackIndex: Int) {
        var dict = UserDefaults.standard.dictionary(forKey: key)
            as? [String: Double] ?? [:]
        let id = "\(bookId)|\(trackIndex)"
        if value == 0 {
            dict.removeValue(forKey: id)
        } else {
            dict[id] = value
        }
        UserDefaults.standard.set(dict, forKey: key)
    }
}

// MARK: - 播放页字幕列表

/// 播放页内嵌字幕（3.13 起对齐 Apple Music 歌词页）：封面飞到
/// 左上角小图后字幕占满封面区，当前句逐字辉光推进、邻句按距离
/// 模糊变淡，手动浏览后 4 秒自动回到当前句。头部（小图+标题+
/// 菜单）由播放页提供，这里只管列表与状态；背景用播放页的氛围
/// 底，不再自带模糊封面层。
struct ListenLyricsListView: View {
    @Environment(ListenPlayerEngine.self) private var engine
    @ObservedObject var loader: ListenLyricsLoader
    /// 同步偏移（秒，正数 = 字幕延后显示）
    var offset: Double
    /// 用户在字幕区有交互（滑动/点句）时回调，播放页据此唤出控制区
    var onInteract: () -> Void

    /// 偏移后的字幕时钟：所有高亮/间奏判定都走它，点句跳转再加回偏移
    private var displayPosition: Double { engine.position - offset }

    @State private var following = true
    @State private var resumeTask: Task<Void, Never>?
    @State private var rowHeights: [Int: CGFloat] = [:]
    /// 对齐驱动任务：scrollPosition 在本布局下真机完全不滚动
    /// （3.28/3.29 日志：每次对齐都「目标行未实现」，视图纹丝
    /// 不动），改回 scrollTo 并加校验步进——scrollTo 远跳会
    /// 分段实现行、逐步逼近（3.27 的两次成功就是这么来的），
    /// 每步验目标行帧是否落在焦点锚点，未对齐就再滚一步，
    /// 最多 8 步；帧带时间戳防旧帧冒充对齐
    @State private var alignTask: Task<Void, Never>?
    /// 行帧缓存（scrollView 坐标系）：普通引用类型存 @State，
    /// 滚动中频繁更新不触发视图刷新
    @State private var frameCache = LyricFrameCache()

    private let lineSpacing: CGFloat = 28
    private let focusPosition: CGFloat = 0.30

    var body: some View {
        Group {
            if loader.isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                        .tint(.white)
                    Text("正在找字幕…")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                }
            } else if let lyrics = loader.lyrics, !lyrics.lines.isEmpty {
                lyricsList(lyrics)
            } else if let message = loader.errorMessage {
                messageState(title: "字幕加载失败", detail: message)
            } else {
                messageState(
                    title: "这本书还没有字幕",
                    detail: "把 .srt / .vtt / .lrc / .ass 字幕文件放进这本书的文件夹，刷新后就能在这里跟读")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear {
            resumeTask?.cancel()
            alignTask?.cancel()
        }
    }

    private func messageState(title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "text.bubble")
                .font(.system(size: 34))
                .foregroundStyle(.white.opacity(0.5))
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
    }

    // MARK: 列表

    private func lyricsList(_ lyrics: LoadedLyrics) -> some View {
        let currentIndex = lyrics.currentLineIndex(at: displayPosition)
        let activeInterlude = lyrics.activeInterludeIndex(at: displayPosition)
        let targetID: String = {
            if let activeInterlude { return "interlude-\(activeInterlude)" }
            return "line-\(currentIndex ?? 0)"
        }()
        return GeometryReader { geo in
            ScrollViewReader { proxy in
                ZStack(alignment: .bottom) {
                    ScrollView {
                        // 非懒加载：LazyVStack 下 scrollTo/scrollPosition
                        // 对未实现行远跳都不可靠（3.27–3.30 三轮真机
                        // 实测：远目标行永远实现不了），全行一次生成
                        // 后 scrollTo 精确落点。章节行数通常 200–300，
                        // 一次布局成本可接受
                        VStack(alignment: .leading, spacing: lineSpacing) {
                            Color.clear.frame(height: geo.size.height * focusPosition)
                            ForEach(lyrics.lines) { line in
                                lyricRow(line, lyrics: lyrics,
                                         currentIndex: currentIndex,
                                         activeInterlude: activeInterlude,
                                         viewportHeight: geo.size.height)
                                if lyrics.hasInterlude(after: line) {
                                    interludeRow(after: line, lyrics: lyrics,
                                                 activeInterlude: activeInterlude,
                                                 viewportHeight: geo.size.height)
                                }
                            }
                            Color.clear.frame(height: geo.size.height * (1 - focusPosition))
                        }
                        .padding(.horizontal, 28)
                    }
                    .scrollIndicators(.hidden)
                    .mask {
                        LinearGradient(
                            stops: [.init(color: .clear, location: 0),
                                    .init(color: .black, location: 0.08),
                                    .init(color: .black, location: 0.92),
                                    .init(color: .clear, location: 1)],
                            startPoint: .top, endPoint: .bottom)
                    }
                    .onScrollPhaseChange { _, phase in
                        switch phase {
                        case .interacting:
                            following = false
                            resumeTask?.cancel()
                            onInteract()
                        case .idle:
                            scheduleResume()
                        default:
                            break
                        }
                    }
                    .onChange(of: targetID) { _, target in
                        guard following else { return }
                        ensureAlignment(to: target, proxy: proxy,
                                        viewportHeight: geo.size.height,
                                        animated: true)
                    }
                    // 位置大跳变（拖进度/点行/切章）立即恢复跟随并定位，
                    // 不等浏览回跟的 4 秒计时
                    .onChange(of: engine.position) { old, new in
                        if abs(new - old) > 3 {
                            following = true
                        }
                    }
                    // 显式 seek（拖进度/点行/切章）确定性恢复跟随并定位：
                    // 只靠位置跳变检测在 3.25 真机漏过（音频跳了字幕没跳），
                    // seek 计数变化就直接定位，不猜
                    .onChange(of: engine.seekSerial) { _, _ in
                        following = true
                        resumeTask?.cancel()
                        let target = lyrics.activeInterludeIndex(at: displayPosition)
                            .map { "interlude-\($0)" }
                            ?? "line-\(lyrics.currentLineIndex(at: displayPosition) ?? 0)"
                        diag("listen", "歌词定位 seekSerial=\(engine.seekSerial) 目标行=\(target) 位置=\(Int(displayPosition))s")
                        ensureAlignment(to: target, proxy: proxy,
                                        viewportHeight: geo.size.height,
                                        animated: true)
                    }
                    // seek 落地后补对齐一次（无动画吸附纠偏）
                    .onChange(of: engine.seekLandedSerial) { _, _ in
                        guard following else { return }
                        let target = lyrics.activeInterludeIndex(at: displayPosition)
                            .map { "interlude-\($0)" }
                            ?? "line-\(lyrics.currentLineIndex(at: displayPosition) ?? 0)"
                        ensureAlignment(to: target, proxy: proxy,
                                        viewportHeight: geo.size.height,
                                        animated: false)
                    }
                    .onChange(of: following) { _, isFollowing in
                        guard isFollowing else { return }
                        ensureAlignment(to: targetID, proxy: proxy,
                                        viewportHeight: geo.size.height,
                                        animated: true)
                    }
                    // 控制区隐藏/唤回时视口高度变化，当前行重新对齐焦点
                    .onChange(of: geo.size.height) { _, _ in
                        guard following else { return }
                        ensureAlignment(to: targetID, proxy: proxy,
                                        viewportHeight: geo.size.height,
                                        animated: false)
                    }
                    .task {
                        ensureAlignment(to: targetID, proxy: proxy,
                                        viewportHeight: geo.size.height,
                                        animated: false)
                    }
                    bottomOverlay(lyrics: lyrics, targetID: targetID, proxy: proxy,
                                  viewportHeight: geo.size.height)
                }
            }
        }
    }

    private func bottomOverlay(lyrics: LoadedLyrics, targetID: String,
                               proxy: ScrollViewProxy,
                               viewportHeight: CGFloat) -> some View {
        // 只留「回到当前行」：字幕文件名不显示（Yuan 2026-12-15 定）
        Group {
            if !following, lyrics.isTimed {
                Button {
                    following = true
                    onInteract()
                    ensureAlignment(to: targetID, proxy: proxy,
                                    viewportHeight: viewportHeight,
                                    animated: true)
                } label: {
                    Label("回到当前行", systemImage: "arrow.down.to.line")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 10)
    }

    private func scheduleResume() {
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            following = true
        }
    }

    // MARK: 对齐驱动

    /// 把目标行步进驱动到焦点锚点并校验：scrollTo 远跳靠估算
    /// 分段实现行、逐步逼近（3.27 两次成功即如此），单次调用
    /// 经常差一截。每步 scrollTo 后轮询目标行帧（40ms 一查、
    /// 最多约 400ms）：对齐立即返回；帧动过后停稳说明这一步
    /// 到头了，再滚一步；最多 8 步。首步带动画、后续步进吸附，
    /// 远跳收敛约 1 秒内。结果记日志（尝试步数/偏差）
    private func ensureAlignment(to target: String, proxy: ScrollViewProxy,
                                 viewportHeight: CGFloat, animated: Bool) {
        alignTask?.cancel()
        alignTask = Task { @MainActor in
            let anchorY = viewportHeight * focusPosition
            let anchor = UnitPoint(x: 0.5, y: focusPosition)
            for attempt in 0..<8 {
                guard !Task.isCancelled, following else { return }
                if let error = alignmentError(of: target, anchorY: anchorY),
                   error <= 2 {
                    diag("listen", "歌词对齐 目标=\(target) 尝试=\(attempt) 已对齐")
                    return
                }
                if animated && attempt == 0 {
                    withAnimation(.spring(response: 0.55, dampingFraction: 0.88)) {
                        proxy.scrollTo(target, anchor: anchor)
                    }
                } else {
                    proxy.scrollTo(target, anchor: anchor)
                }
                // 轮询等这一步落定：对齐返回；帧停稳则进入下一步
                var lastFrame: CGRect?
                var stablePolls = 0
                for _ in 0..<10 {
                    try? await Task.sleep(for: .milliseconds(40))
                    guard !Task.isCancelled, following else { return }
                    if let error = alignmentError(of: target, anchorY: anchorY),
                       error <= 2 {
                        diag("listen", "歌词对齐 目标=\(target) 尝试=\(attempt) 已对齐")
                        return
                    }
                    let frame = freshFrame(of: target)
                    if let frame, let lastFrame,
                       abs(frame.minY - lastFrame.minY) < 0.5,
                       abs(frame.height - lastFrame.height) < 0.5 {
                        stablePolls += 1
                        if stablePolls >= 2 { break }
                    } else {
                        stablePolls = 0
                    }
                    lastFrame = frame
                }
            }
            guard !Task.isCancelled, following else { return }
            let error = alignmentError(of: target, anchorY: anchorY)
            diag("listen", "歌词对齐 目标=\(target) 八次未对齐 偏差=\(error.map { "\(Int($0))pt" } ?? "目标行未实现")")
        }
    }

    /// 目标行的新鲜帧：超过 0.35 秒没更新的帧视为行已被回收，
    /// 不拿旧帧判对齐（3.29 复查发现的假对齐风险）
    private func freshFrame(of target: String) -> CGRect? {
        let entry: (frame: CGRect, at: Date)?
        if target.hasPrefix("interlude-"),
           let index = Int(target.dropFirst("interlude-".count)) {
            entry = frameCache.interludes[index]
        } else if target.hasPrefix("line-"),
                  let index = Int(target.dropFirst("line-".count)) {
            entry = frameCache.lines[index]
        } else {
            entry = nil
        }
        guard let entry, Date().timeIntervalSince(entry.at) <= 0.35 else {
            return nil
        }
        return entry.frame
    }

    /// 目标行锚点与焦点锚点的偏差（pt）；目标行还没实现时返回 nil
    private func alignmentError(of target: String, anchorY: CGFloat) -> CGFloat? {
        guard let frame = freshFrame(of: target) else { return nil }
        return abs(frame.minY + frame.height * focusPosition - anchorY)
    }

    // MARK: 行

    private func lyricRow(_ line: LyricLine, lyrics: LoadedLyrics,
                          currentIndex: Int?, activeInterlude: Int?,
                          viewportHeight: CGFloat) -> some View {
        let isCurrent = line.index == currentIndex
        return Button {
            if lyrics.isTimed {
                engine.seek(toGlobal: lyrics.globalTime(of: line) + offset)
                following = true
                onInteract()
            }
        } label: {
            Group {
                if lyrics.isTimed {
                    if isCurrent {
                        ListenLyricGlowText(
                            line: line,
                            lineStartGlobal: lyrics.globalTime(of: line),
                            duration: wordDuration(line, lyrics: lyrics),
                            offset: offset)
                    } else {
                        Text(line.text)
                            .font(.system(size: 26, weight: .heavy))
                            .foregroundStyle(.white)
                            .lineSpacing(6)
                    }
                } else {
                    Text(line.text)
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineSpacing(6)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(LyricRowButtonStyle())
        .id("line-\(line.index)")
        .onGeometryChange(for: CGRect.self,
                          of: { $0.frame(in: .scrollView(axis: .vertical)) }) { frame in
            frameCache.lines[line.index] = (frame, Date())
        }
        .onDisappear { frameCache.lines[line.index] = nil }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            if abs((rowHeights[line.index] ?? 0) - height) > 0.5 {
                rowHeights[line.index] = height
            }
        }
        .scaleEffect(isCurrent ? 1.03 : 1, anchor: .leading)
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: isCurrent)
        .visualEffect { [rowHeights] content, proxy in
            // 无时间轴时距离效果归零（不能提前 return content，
            // visualEffect 闭包两个分支类型必须一致）
            let frame = proxy.frame(in: .scrollView(axis: .vertical))
            let anchorY = viewportHeight * focusPosition
            let centerY = frame.minY + frame.height / 2
            let stride = (rowHeights[line.index] ?? 60) + lineSpacing
            let distance = lyrics.isTimed
                ? abs(centerY - anchorY) / max(stride, 1) : 0
            let blur = min(max(distance - 1.35, 0) * 3.1, 10) * 0.8
            let opacity: Double = {
                if distance <= 1 { return 1 - 0.44 * distance }
                if distance <= 2 { return 0.56 - 0.22 * (distance - 1) }
                return max(0.12, 0.34 - 0.07 * (distance - 2))
            }()
            let emphasis = isCurrent ? 1.0 : 0.52
            return content
                .blur(radius: blur)
                .opacity(lyrics.isTimed
                    ? opacity * emphasis + (isCurrent ? 0 : 0.1) : 1)
        }
    }

    private func wordDuration(_ line: LyricLine, lyrics: LoadedLyrics) -> Double {
        let nextStart = lyrics.lines.indices.contains(line.index + 1)
            ? lyrics.lines[line.index + 1].time : nil
        return ListenLyricWordProgress.effectiveDuration(
            line: line, nextStart: nextStart,
            rate: lyrics.calibratedCharsPerSecond)
    }

    private func interludeRow(after line: LyricLine, lyrics: LoadedLyrics,
                              activeInterlude: Int?,
                              viewportHeight: CGFloat) -> some View {
        let isActive = activeInterlude == line.index
        return Button {
            engine.seek(toGlobal: lyrics.globalTime(of: line)
                + lyrics.estimatedDuration(of: line) + 1 + offset)
            following = true
            onInteract()
        } label: {
            InterludeDots(progress: isActive
                ? lyrics.interludeProgress(after: line, at: displayPosition) : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(LyricRowButtonStyle())
        .id("interlude-\(line.index)")
        .onGeometryChange(for: CGRect.self,
                          of: { $0.frame(in: .scrollView(axis: .vertical)) }) { frame in
            frameCache.interludes[line.index] = (frame, Date())
        }
        .onDisappear { frameCache.interludes[line.index] = nil }
        .scaleEffect(isActive ? 1.03 : 1, anchor: .leading)
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: isActive)
        .visualEffect { content, proxy in
            let frame = proxy.frame(in: .scrollView(axis: .vertical))
            let anchorY = viewportHeight * focusPosition
            let centerY = frame.minY + frame.height / 2
            let distance = abs(centerY - anchorY) / 60
            let blur = min(max(distance - 1.35, 0) * 3.1, 10) * 0.8
            let opacity: Double = {
                if distance <= 1 { return 1 - 0.44 * distance }
                if distance <= 2 { return 0.56 - 0.22 * (distance - 1) }
                return max(0.12, 0.34 - 0.07 * (distance - 2))
            }()
            return content
                .blur(radius: blur)
                .opacity(opacity * (isActive ? 1.0 : 0.52) + (isActive ? 0 : 0.1))
        }
    }
}

/// 字幕行帧缓存（scrollView 坐标系）：对齐校验用。引用类型，
/// 滚动中每帧更新不触发视图刷新；帧带时刻，行被回收后
/// onDisappear 清除、过期帧不作数
private final class LyricFrameCache {
    var lines: [Int: (frame: CGRect, at: Date)] = [:]
    var interludes: [Int: (frame: CGRect, at: Date)] = [:]
}

/// 当前句逐字辉光：逐字点亮度驱动每字不透明度，整句带柔光阴影。
/// 引擎 position 是 0.25 秒一跳，逐字推进用锚点插值补到帧级，
/// 否则高亮会一顿一顿地跳。
private struct ListenLyricGlowText: View {
    @Environment(ListenPlayerEngine.self) private var engine
    let line: LyricLine
    let lineStartGlobal: Double
    let duration: Double
    var offset: Double = 0
    @State private var anchorPosition: Double = 0
    @State private var anchorDate: Date = .now

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                paused: !engine.isPlaying)) { context in
            let display = engine.isPlaying
                ? anchorPosition
                    + context.date.timeIntervalSince(anchorDate)
                        * engine.effectiveSpeed
                : engine.position
            Text(attributed(displayTime: display))
                .font(.system(size: 26, weight: .heavy))
                .lineSpacing(6)
                .shadow(color: .white.opacity(0.45), radius: 12)
                .shadow(color: .white.opacity(0.25), radius: 4)
        }
        .onAppear {
            anchorPosition = engine.position
            anchorDate = .now
        }
        .onChange(of: engine.position) { _, position in
            anchorPosition = position
            anchorDate = .now
        }
    }

    private func attributed(displayTime: Double) -> AttributedString {
        let brightness = ListenLyricWordProgress.brightness(
            line: line, lineTime: displayTime - offset - lineStartGlobal,
            duration: duration)
        var result = AttributedString()
        for (index, char) in line.text.enumerated() {
            var run = AttributedString(String(char))
            let value = brightness.indices.contains(index) ? brightness[index] : 1
            run.foregroundColor = .white.opacity(0.36 + 0.64 * value)
            result += run
        }
        return result
    }
}

private struct LyricRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct InterludeDots: View {
    var progress: Double

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.white.opacity(dotOpacity(index)))
                    .frame(width: 9, height: 9)
                    .scaleEffect(dotScale(index))
            }
        }
        .padding(.vertical, 4)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: progress)
    }

    private func dotOpacity(_ index: Int) -> Double {
        let threshold = Double(index + 1) / 3
        return progress >= threshold - 0.15 ? 0.95 : 0.3
    }

    private func dotScale(_ index: Int) -> CGFloat {
        let threshold = Double(index + 1) / 3
        return progress >= threshold - 0.15 ? 1.15 : 1
    }
}
