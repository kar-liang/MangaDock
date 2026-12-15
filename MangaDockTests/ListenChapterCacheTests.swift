import XCTest
@testable import MangaDock

final class ListenChapterCacheTests: XCTestCase {

    func testCacheableDuration() {
        XCTAssertTrue(ListenChapterCache.isCacheable(duration: 1089))
        XCTAssertTrue(ListenChapterCache.isCacheable(duration: 7200))
        XCTAssertFalse(ListenChapterCache.isCacheable(duration: 7201))
        XCTAssertFalse(ListenChapterCache.isCacheable(duration: 0))
        XCTAssertFalse(ListenChapterCache.isCacheable(duration: -5))
    }

    func testFileExtensionMapping() {
        XCTAssertEqual(ListenChapterCache.fileExtension(forMimeType: "audio/mpeg"), "mp3")
        XCTAssertEqual(ListenChapterCache.fileExtension(forMimeType: "audio/mp4"), "m4a")
        XCTAssertEqual(ListenChapterCache.fileExtension(forMimeType: "audio/x-m4a"), "m4a")
        XCTAssertEqual(ListenChapterCache.fileExtension(forMimeType: "AUDIO/FLAC"), "flac")
        XCTAssertEqual(ListenChapterCache.fileExtension(forMimeType: nil), "mp3")
        XCTAssertEqual(ListenChapterCache.fileExtension(forMimeType: "audio/unknown"), "mp3")
    }

    func testFileNameIsStableAndScoped() {
        let name = ListenChapterCache.fileName(
            accountId: "acc1", bookId: "book1", streamIndex: 3, fileExtension: "mp3")
        XCTAssertEqual(name, "acc1-book1-3.mp3")
        let other = ListenChapterCache.fileName(
            accountId: "acc1", bookId: "book1", streamIndex: 4, fileExtension: "mp3")
        XCTAssertNotEqual(name, other)
    }

    func testEvictionPicksOldestFirstAndKeepsProtected() {
        let base = Date(timeIntervalSince1970: 1_000_000)
        let files = [
            ListenChapterCache.CachedFileInfo(name: "a.mp3", size: 300, modified: base),
            ListenChapterCache.CachedFileInfo(name: "b.mp3", size: 300, modified: base.addingTimeInterval(10)),
            ListenChapterCache.CachedFileInfo(name: "c.mp3", size: 300, modified: base.addingTimeInterval(20)),
        ]
        // 总量 900，上限 500：先淘汰最旧的 a，再淘汰 b（c 受保护也轮不到）
        let victims = ListenChapterCache.evictionVictims(
            files: files, capBytes: 500, keeping: ["c.mp3"])
        XCTAssertEqual(victims, ["a.mp3", "b.mp3"])
    }

    func testEvictionSkipsProtectedEvenIfOldest() {
        let base = Date(timeIntervalSince1970: 1_000_000)
        let files = [
            ListenChapterCache.CachedFileInfo(name: "playing.mp3", size: 400, modified: base),
            ListenChapterCache.CachedFileInfo(name: "old.mp3", size: 400, modified: base.addingTimeInterval(10)),
        ]
        let victims = ListenChapterCache.evictionVictims(
            files: files, capBytes: 500, keeping: ["playing.mp3"])
        XCTAssertEqual(victims, ["old.mp3"])
    }

    func testPlayableExtensionRemuxesMP3Only() {
        XCTAssertEqual(ListenChapterCache.playableExtension(sourceExtension: "mp3"), "m4a")
        XCTAssertEqual(ListenChapterCache.playableExtension(sourceExtension: "m4a"), "m4a")
        XCTAssertEqual(ListenChapterCache.playableExtension(sourceExtension: "flac"), "flac")
        XCTAssertEqual(ListenChapterCache.playableExtension(sourceExtension: "wav"), "wav")
    }

    func testEvictionNoneWhenUnderCap() {
        let files = [
            ListenChapterCache.CachedFileInfo(name: "a.mp3", size: 100, modified: Date()),
        ]
        XCTAssertTrue(ListenChapterCache.evictionVictims(
            files: files, capBytes: 500, keeping: []).isEmpty)
    }
}
