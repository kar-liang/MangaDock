import XCTest
@testable import MangaDock

final class ListenLyricsTests: XCTestCase {

    // MARK: 解析

    func testParseSRT() {
        let srt = """
        1
        00:00:01,000 --> 00:00:04,500
        第一句字幕

        2
        00:01:02,250 --> 00:01:05,000
        第二句
        跨两行
        """
        let lines = ListenLyricsParser.parse(text: srt, ext: "srt")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].time ?? -1, 1.0, accuracy: 0.001)
        XCTAssertEqual(lines[0].text, "第一句字幕")
        XCTAssertEqual(lines[1].time ?? -1, 62.25, accuracy: 0.001)
        XCTAssertEqual(lines[1].text, "第二句 跨两行")
    }

    func testParseVTTStripsTags() {
        let vtt = """
        WEBVTT

        00:00:03.000 --> 00:00:06.000
        <b>加粗</b>的一句
        """
        let lines = ListenLyricsParser.parse(text: vtt, ext: "vtt")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].text, "加粗的一句")
    }

    func testParseLRCMultiTagAndOffset() {
        let lrc = """
        [ti:测试]
        [offset:500]
        [00:10.00][00:20.50]重复的一句
        [01:00.00]另一句
        """
        let lines = ListenLyricsParser.parse(text: lrc, ext: "lrc")
        XCTAssertEqual(lines.count, 3)
        // offset 500ms 表示提前显示：10.0 - 0.5 = 9.5
        XCTAssertEqual(lines[0].time ?? -1, 9.5, accuracy: 0.001)
        XCTAssertEqual(lines[1].time ?? -1, 20.0, accuracy: 0.001)
        XCTAssertEqual(lines[2].time ?? -1, 59.5, accuracy: 0.001)
    }

    func testParseASS() {
        let ass = """
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:05.00,0:00:08.00,Default,,0,0,0,,{\\an8}你好，世界
        """
        let lines = ListenLyricsParser.parse(text: ass, ext: "ass")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].time ?? -1, 5.0, accuracy: 0.001)
        XCTAssertEqual(lines[0].text, "你好，世界")
    }

    func testParsePlainTextUntimed() {
        let lines = ListenLyricsParser.parse(text: "第一行\n\n第二行", ext: "txt")
        XCTAssertEqual(lines.count, 2)
        XCTAssertNil(lines[0].time)
    }

    func testDecodeGBK() {
        // 「字幕」的 GBK 字节
        let data = Data([0xD7, 0xD6, 0xC4, 0xBB])
        XCTAssertEqual(ListenLyricsParser.decodeText(data), "字幕")
    }

    // MARK: 匹配

    private func makeDetail(audioNames: [String],
                            files: [(String, String)],
                            embedded: String? = nil) -> ABSBookDetail {
        let audioJSON = audioNames.enumerated().map { index, name in
            """
            {"index": \(index + 1), "ino": "a\(index)",
             "metadata": {"filename": "\(name)"},
             "metaTags": \(embedded.map { "{\"tagLyrics\": \"\($0)\"}" } ?? "{}")}
            """
        }.joined(separator: ",")
        let filesJSON = files.map { name, ext in
            """
            {"ino": "f-\(name)", "metadata": {"filename": "\(name)", "ext": "\(ext)"},
             "isSupplementary": true}
            """
        }.joined(separator: ",")
        let json = """
        {"id": "book1", "libraryId": "lib1",
         "media": {"metadata": {"title": "测试书", "authors": [], "narrators": [],
                                 "series": [], "genres": []},
                   "chapters": [], "audioFiles": [\(audioJSON)]},
         "libraryFiles": [\(filesJSON)]}
        """
        return try! JSONDecoder().decode(ABSBookDetail.self, from: Data(json.utf8))
    }

    func testResolveSameBasename() {
        let detail = makeDetail(
            audioNames: ["01 - 第1章.mp3", "02 - 第2章.mp3"],
            files: [("02 - 第2章.srt", ".srt"), ("01 - 第1章.srt", ".srt")])
        let resolution = ListenLyricsResolver.resolve(
            detail: detail, trackIndex: 1, trackStartOffset: 600)
        guard case .file(let file, let basis) = resolution else {
            return XCTFail("应匹配到同名字幕")
        }
        XCTAssertEqual(file.filename, "02 - 第2章.srt")
        XCTAssertEqual(basis, .trackLocal(startOffset: 600))
    }

    func testResolveSingleSubtitleMultiFileIsGlobal() {
        let detail = makeDetail(
            audioNames: ["01.mp3", "02.mp3"],
            files: [("全书字幕.srt", ".srt")])
        let resolution = ListenLyricsResolver.resolve(
            detail: detail, trackIndex: 1, trackStartOffset: 600)
        guard case .file(_, let basis) = resolution else {
            return XCTFail("应匹配到唯一字幕")
        }
        XCTAssertEqual(basis, .global)
    }

    func testResolveEmbeddedFallback() {
        let detail = makeDetail(
            audioNames: ["01.mp3"], files: [],
            embedded: "[00:01.00]内嵌一句")
        let resolution = ListenLyricsResolver.resolve(
            detail: detail, trackIndex: 0, trackStartOffset: 0)
        guard case .embedded(let text, _) = resolution else {
            return XCTFail("应退到内嵌歌词")
        }
        XCTAssertTrue(text.contains("内嵌一句"))
    }

    func testResolveChapterNumberStrippedPrefix() {
        // 字幕不带轨道序号前缀，靠章号对位
        let detail = makeDetail(
            audioNames: ["01 - 第1章.mp3", "02 - 第2章.mp3"],
            files: [("第2章.srt", ".srt"), ("第1章.srt", ".srt")])
        let resolution = ListenLyricsResolver.resolve(
            detail: detail, trackIndex: 1, trackStartOffset: 600)
        guard case .file(let file, _) = resolution else {
            return XCTFail("应按章号匹配")
        }
        XCTAssertEqual(file.filename, "第2章.srt")
    }

    func testResolveChapterNumberTenVsTwo() {
        // 章号按数值比：「第10章」不能配到第 2 章
        let audios = (1...10).map { "\($0) - 第\($0)章.mp3" }
        let detail = makeDetail(
            audioNames: audios,
            files: [("第10章.srt", ".srt"), ("第2章.srt", ".srt")])
        let resolution = ListenLyricsResolver.resolve(
            detail: detail, trackIndex: 9, trackStartOffset: 0)
        guard case .file(let file, _) = resolution else {
            return XCTFail("应按章号匹配到第10章")
        }
        XCTAssertEqual(file.filename, "第10章.srt")
    }

    func testResolveMissingChapterDoesNotBorrowNeighbor() {
        // 第2章没字幕：不拿别章的顶替
        let detail = makeDetail(
            audioNames: ["01 - 第1章.mp3", "02 - 第2章.mp3", "03 - 第3章.mp3"],
            files: [("第1章.srt", ".srt"), ("第3章.srt", ".srt")])
        XCTAssertNil(ListenLyricsResolver.resolve(
            detail: detail, trackIndex: 1, trackStartOffset: 600))
    }

    func testResolveChineseNumeralChapter() {
        let detail = makeDetail(
            audioNames: ["第十二章.mp3"],
            files: [("12.srt", ".srt")])
        let resolution = ListenLyricsResolver.resolve(
            detail: detail, trackIndex: 0, trackStartOffset: 0)
        guard case .file(let file, _) = resolution else {
            return XCTFail("中文数字章号应能对位")
        }
        XCTAssertEqual(file.filename, "12.srt")
    }

    func testResolveSingleFilePrefersSRT() {
        let detail = makeDetail(
            audioNames: ["全书.mp3"],
            files: [("全书.lrc", ".lrc"), ("全书.srt", ".srt")])
        let resolution = ListenLyricsResolver.resolve(
            detail: detail, trackIndex: 0, trackStartOffset: 0)
        guard case .file(let file, _) = resolution else {
            return XCTFail("同名应优先")
        }
        XCTAssertEqual(file.filename, "全书.srt")
    }

    func testResolveNone() {
        let detail = makeDetail(audioNames: ["01.mp3"], files: [("cover.jpg", ".jpg")])
        XCTAssertNil(ListenLyricsResolver.resolve(
            detail: detail, trackIndex: 0, trackStartOffset: 0))
    }

    // MARK: 高亮定位

    func testCurrentLineIndexTrackLocal() {
        let lyrics = LoadedLyrics(
            lines: [LyricLine(time: 0, text: "a", index: 0),
                    LyricLine(time: 10, text: "b", index: 1),
                    LyricLine(time: 20, text: "c", index: 2)],
            basis: .trackLocal(startOffset: 600), sourceName: "x.srt")
        XCTAssertEqual(lyrics.currentLineIndex(atGlobalPosition: 605), 0)
        XCTAssertEqual(lyrics.currentLineIndex(atGlobalPosition: 615), 1)
        XCTAssertNil(lyrics.currentLineIndex(atGlobalPosition: 100))
    }

    // MARK: 逐字时间

    func testParseASSKaraokeWords() {
        let ass = """
        Dialogue: 0,0:00:05.00,0:00:09.00,Default,,0,0,0,,{\\k50}爱{\\k30}你{\\k80}爱{\\k60}我
        """
        let lines = ListenLyricsParser.parse(text: ass, ext: "ass")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].text, "爱你爱我")
        let words = try? XCTUnwrap(lines[0].words)
        XCTAssertEqual(words?.count, 4)
        XCTAssertEqual(words?[0].start ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(words?[1].start ?? -1, 0.5, accuracy: 0.001)
        XCTAssertEqual(words?[2].start ?? -1, 0.8, accuracy: 0.001)
        XCTAssertEqual(words?[3].start ?? -1, 1.6, accuracy: 0.001)
    }

    func testParseVTTInlineWords() {
        let vtt = """
        WEBVTT

        00:00:05.000 --> 00:00:09.000
        爱你 <00:00:06.500>爱我
        """
        let lines = ListenLyricsParser.parse(text: vtt, ext: "vtt")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].text, "爱你 爱我")
        XCTAssertEqual(lines[0].words?.count, 2)
        XCTAssertEqual(lines[0].words?[1].start ?? -1, 1.5, accuracy: 0.001)
    }

    func testParseLRCInlineWords() {
        let lrc = "[00:05.00]爱<00:05.50>你<00:06.00>爱我"
        let lines = ListenLyricsParser.parse(text: lrc, ext: "lrc")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].text, "爱你爱我")
        XCTAssertEqual(lines[0].words?.count, 3)
        XCTAssertEqual(lines[0].words?[2].start ?? -1, 1.0, accuracy: 0.001)
    }

    func testParseNoWordsLeavesNil() {
        let srt = """
        1
        00:00:05,000 --> 00:00:09,000
        普通一行
        """
        let lines = ListenLyricsParser.parse(text: srt, ext: "srt")
        XCTAssertEqual(lines.count, 1)
        XCTAssertNil(lines[0].words)
    }

    func testWordBrightnessSynthesized() {
        let line = LyricLine(time: 0, text: "爱你爱我")
        let before = ListenLyricWordProgress.brightness(
            line: line, lineTime: -1, duration: 4)
        XCTAssertEqual(before, [0, 0, 0, 0])
        let after = ListenLyricWordProgress.brightness(
            line: line, lineTime: 5, duration: 4)
        XCTAssertEqual(after, [1, 1, 1, 1])
        let middle = ListenLyricWordProgress.brightness(
            line: line, lineTime: 2, duration: 4)
        XCTAssertEqual(middle[0], 1)
        XCTAssertEqual(middle[1], 1)
        XCTAssertTrue(middle[2] > 0 && middle[2] < 1)
        XCTAssertEqual(middle[3], 0)
    }

    func testWordBrightnessWithRealWords() {
        // 第二个词在 3 秒才开始：2.8 秒时第一词已亮、第二词未亮
        let line = LyricLine(time: 0, text: "爱你爱我", words: [
            LyricWord(start: 0, text: "爱你"),
            LyricWord(start: 3, text: "爱我"),
        ])
        let values = ListenLyricWordProgress.brightness(
            line: line, lineTime: 2.8, duration: 4)
        XCTAssertEqual(values[0], 1)
        XCTAssertEqual(values[1], 1)
        XCTAssertEqual(values[2], 0)
        XCTAssertEqual(values[3], 0)
    }

    func testCalibratedRateFromLineGaps() {
        // 每句 10 字、句距 2 秒 → 5 字/秒；一句 20 秒长停顿不污染中位数
        var lines: [LyricLine] = []
        for i in 0..<8 {
            lines.append(LyricLine(time: Double(i * 2),
                                   text: "一二三四五六七八九十", index: i))
        }
        lines.append(LyricLine(time: 100, text: "一二三四五六七八九十", index: 8))
        let lyrics = LoadedLyrics(lines: lines, basis: .global, sourceName: "x.lrc")
        XCTAssertEqual(lyrics.calibratedCharsPerSecond, 5, accuracy: 0.01)
        // 样本不足退回默认
        let few = LoadedLyrics(
            lines: [LyricLine(time: 0, text: "一二三四五六七八九十", index: 0),
                    LyricLine(time: 2, text: "一二三四五六七八九十", index: 1)],
            basis: .global, sourceName: "x.lrc")
        XCTAssertEqual(few.calibratedCharsPerSecond, 4.2, accuracy: 0.001)
    }

    func testEstimatedDurationUsesRate() {
        let fast = ListenLyricWordProgress.estimatedDuration(
            text: "一二三四五六七八九十", rate: 5)
        XCTAssertEqual(fast, 2, accuracy: 0.001)
    }

    func testEffectiveDurationCapsLongGap() {
        let line = LyricLine(time: 0, text: "爱你爱我")  // 估算约 1.2 秒
        let duration = ListenLyricWordProgress.effectiveDuration(
            line: line, nextStart: 30)
        XCTAssertEqual(duration, 1.2 * 1.3, accuracy: 0.01)
        let tight = ListenLyricWordProgress.effectiveDuration(
            line: line, nextStart: 0.8)
        XCTAssertEqual(tight, 0.8, accuracy: 0.001)
    }
}
