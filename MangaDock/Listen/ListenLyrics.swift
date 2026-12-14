import Foundation
import SwiftUI

/// 字幕（歌词页）：Yuan 给部分有声书做了本地字幕，放进书文件夹后
/// ABS 会把它们列进 item 的 libraryFiles，这里按当前音频文件匹配、
/// 下载、解析成带时间轴的行，播放时同步高亮。
/// 支持 SRT / LRC / VTT / ASS / 纯文本；音频标签内嵌歌词作兜底。

struct LyricLine: Equatable, Identifiable {
    var time: Double?
    var text: String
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
            let cleaned = stripTags(body)
            if !cleaned.isEmpty {
                result.append(LyricLine(time: start, text: cleaned))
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
                result.append(LyricLine(time: max(0, time), text: body))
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
            let cleaned = stripTags(body)
                .replacingOccurrences(of: "\\N", with: " ")
                .replacingOccurrences(of: "\\n", with: " ")
                .replacingOccurrences(of: "\\h", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if !cleaned.isEmpty {
                result.append(LyricLine(time: start, text: cleaned))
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

// MARK: - 字幕页

struct ListenLyricsView: View {
    @Environment(ListenPlayerEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss
    @StateObject private var loader = ListenLyricsLoader()
    @State private var following = true

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                content
            }
            .navigationTitle(engine.currentChapter?.title ?? "字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .presentationDetents([.large])
        .task(id: "\(engine.bookId ?? "")|\(engine.currentTrackIndex)") {
            following = true
            guard let bookId = engine.bookId,
                  let accountId = engine.currentAccountId else { return }
            await loader.load(bookId: bookId, accountId: accountId,
                              trackIndex: engine.currentTrackIndex,
                              trackStartOffset: engine.currentTrackStartOffset)
        }
    }

    @ViewBuilder
    private var content: some View {
        if loader.isLoading {
            ProgressView("正在找字幕…")
                .tint(.white)
                .foregroundStyle(.white)
        } else if let error = loader.errorMessage {
            VStack(spacing: 12) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Button("重试") {
                    Task {
                        guard let bookId = engine.bookId,
                              let accountId = engine.currentAccountId else { return }
                        await loader.load(bookId: bookId, accountId: accountId,
                                          trackIndex: engine.currentTrackIndex,
                                          trackStartOffset: engine.currentTrackStartOffset)
                    }
                }
                .buttonStyle(.bordered)
            }
            .padding()
        } else if let lyrics = loader.lyrics, !lyrics.lines.isEmpty {
            lyricsList(lyrics)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 40))
                    .foregroundStyle(.white.opacity(0.5))
                Text("这本书还没有字幕")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("把 srt / lrc / vtt / ass 字幕文件放进书的文件夹（和音频同名最佳），ABS 扫描后这里就能同步显示。")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 36)
        }
    }

    private func lyricsList(_ lyrics: LoadedLyrics) -> some View {
        let currentIndex = lyrics.timed
            ? lyrics.currentLineIndex(atGlobalPosition: engine.position) : nil
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 16) {
                    ForEach(lyrics.lines) { line in
                        lyricRow(line, isCurrent: line.index == currentIndex,
                                 lyrics: lyrics)
                            .id(line.index)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 32)
            }
            .scrollIndicators(.hidden)
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { following = false }
            }
            .onChange(of: currentIndex) { _, index in
                guard following, let index else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
            .onAppear {
                if let currentIndex {
                    proxy.scrollTo(currentIndex, anchor: .center)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if lyrics.timed && !following {
                    Button {
                        following = true
                        if let currentIndex {
                            withAnimation(.easeInOut(duration: 0.35)) {
                                proxy.scrollTo(currentIndex, anchor: .center)
                            }
                        }
                    } label: {
                        Label("回到当前行", systemImage: "location.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.16), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .padding(16)
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text(lyrics.sourceName)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.4))
                    .padding(.bottom, 6)
            }
        }
    }

    private func lyricRow(_ line: LyricLine, isCurrent: Bool,
                          lyrics: LoadedLyrics) -> some View {
        Button {
            if let time = line.time {
                engine.seek(toGlobal: lyrics.basis.globalTime(for: time))
                following = true
            }
        } label: {
            Text(line.text)
                .font(isCurrent ? .title3.weight(.semibold) : .body)
                .foregroundStyle(isCurrent ? .white : .white.opacity(0.5))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(line.time == nil)
    }
}
