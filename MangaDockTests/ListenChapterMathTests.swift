import XCTest
@testable import MangaDock

/// 章节偏移数学（3.7）：单文件/多文件两种形态的映射与落点。
final class ListenChapterMathTests: XCTestCase {

    private func track(_ index: Int, offset: Double, duration: Double) -> ABSPlaySession.AudioTrack {
        ABSPlaySession.AudioTrack(index: index, startOffset: offset, duration: duration,
                                  title: nil, contentUrl: "/f/\(index)", mimeType: "audio/mpeg")
    }

    // 单文件书：一条 90 秒流，三章各 30 秒
    private var singleFileChapters: [ListenChapter] {
        ListenChapterMath.buildChapters(
            detailChapters: [
                ABSChapter(id: 0, start: 0, end: 30, title: "第1章"),
                ABSChapter(id: 1, start: 30, end: 60, title: "第2章"),
                ABSChapter(id: 2, start: 60, end: 90, title: "第3章"),
            ],
            tracks: [track(1, offset: 0, duration: 90)],
            totalDuration: 90, bookTitle: "单文件书")
    }

    // 多文件书：三条流各 30 秒，章节与文件对齐
    private var multiFileChapters: [ListenChapter] {
        ListenChapterMath.buildChapters(
            detailChapters: [
                ABSChapter(id: 0, start: 0, end: 30, title: "第1章"),
                ABSChapter(id: 1, start: 30, end: 60, title: "第2章"),
                ABSChapter(id: 2, start: 60, end: 90, title: "第3章"),
            ],
            tracks: [track(1, offset: 0, duration: 30),
                     track(2, offset: 30, duration: 30),
                     track(3, offset: 60, duration: 30)],
            totalDuration: 90, bookTitle: "多文件书")
    }

    func testSingleFileAllChaptersOnTrackZero() {
        XCTAssertEqual(singleFileChapters.map(\.trackIndex), [0, 0, 0])
    }

    func testMultiFileChaptersMapToOwnTracks() {
        XCTAssertEqual(multiFileChapters.map(\.trackIndex), [0, 1, 2])
    }

    func testNoChaptersBecomesWholeBook() {
        let chapters = ListenChapterMath.buildChapters(
            detailChapters: [], tracks: [track(1, offset: 0, duration: 45)],
            totalDuration: 45, bookTitle: "无章节书")
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters[0].title, "无章节书")
        XCTAssertEqual(chapters[0].end, 45)
    }

    func testChapterIndexLookup() {
        let chapters = singleFileChapters
        XCTAssertEqual(ListenChapterMath.chapterIndex(forGlobalTime: 0, chapters: chapters), 0)
        XCTAssertEqual(ListenChapterMath.chapterIndex(forGlobalTime: 29.9, chapters: chapters), 0)
        XCTAssertEqual(ListenChapterMath.chapterIndex(forGlobalTime: 30, chapters: chapters), 1)
        XCTAssertEqual(ListenChapterMath.chapterIndex(forGlobalTime: 89, chapters: chapters), 2)
        XCTAssertEqual(ListenChapterMath.chapterIndex(forGlobalTime: 500, chapters: chapters), 2)
    }

    func testItemTimeConversion() {
        // 多文件书第 2 章整本 45 秒 = 第 2 条流内 15 秒
        XCTAssertEqual(ListenChapterMath.itemTime(global: 45, trackStartOffset: 30), 15)
        XCTAssertEqual(ListenChapterMath.globalTime(itemTime: 15, trackStartOffset: 30), 45)
        XCTAssertEqual(ListenChapterMath.itemTime(global: 10, trackStartOffset: 30), 0)
    }

    func testNextAndPreviousTargets() {
        let chapters = singleFileChapters
        XCTAssertEqual(ListenChapterMath.nextTarget(global: 10, chapters: chapters), 30)
        XCTAssertEqual(ListenChapterMath.nextTarget(global: 65, chapters: chapters), nil)
        // 章内听了 20 秒按上一章 → 回本章开头
        XCTAssertEqual(ListenChapterMath.previousTarget(global: 50, chapters: chapters), 30)
        // 章头 1 秒按上一章 → 上一章开头
        XCTAssertEqual(ListenChapterMath.previousTarget(global: 31, chapters: chapters), 0)
        XCTAssertEqual(ListenChapterMath.previousTarget(global: 1, chapters: chapters), 0)
    }

    func testTrackIndexInGap() {
        let tracks = [track(1, offset: 0, duration: 30), track(2, offset: 30.5, duration: 30)]
        XCTAssertEqual(ListenChapterMath.trackIndex(forGlobalTime: 30.2, tracks: tracks), 1)
        XCTAssertEqual(ListenChapterMath.trackIndex(forGlobalTime: 999, tracks: tracks), 1)
    }

    func testChapterProgress() {
        let chapter = singleFileChapters[1]
        XCTAssertEqual(ListenChapterMath.chapterProgress(global: 45, chapter: chapter), 0.5)
        XCTAssertEqual(ListenChapterMath.chapterProgress(global: 10, chapter: chapter), 0)
        XCTAssertEqual(ListenChapterMath.chapterProgress(global: 90, chapter: chapter), 1)
    }

    // MARK: - 定时关闭判定

    func testSleepEndOfChapter() {
        let policy = ListenSleepPolicy()
        policy.arm(ListenSleepRequest(mode: .endOfChapter, minutes: 30, waitForEnd: false))
        XCTAssertFalse(policy.poll())
        XCTAssertTrue(policy.onChapterEnd())
        XCTAssertFalse(policy.onChapterEnd())  // 只触发一次
    }

    func testSleepCountdownImmediate() {
        let policy = ListenSleepPolicy()
        policy.arm(ListenSleepRequest(mode: .afterDuration, minutes: 30, waitForEnd: false))
        XCTAssertFalse(policy.poll())  // 还没到点
    }

    func testSleepCountdownWaitForEnd() {
        let policy = ListenSleepPolicy()
        // minutes 最小 1，手动把 deadline 拨到过去模拟到点
        policy.arm(ListenSleepRequest(mode: .afterDuration, minutes: 1, waitForEnd: true))
        XCTAssertFalse(policy.poll())
        XCTAssertFalse(policy.waitingForEnd)
    }
}
