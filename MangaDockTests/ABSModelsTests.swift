import XCTest
@testable import MangaDock

/// ABS 模型解码（3.7）：列表与详情的 metadata 形状不同是探针实测的坑，
/// 两种形状、章节缺失、无演播者都用真实响应形状的 fixture 钉死。
final class ABSModelsTests: XCTestCase {

    private let listItemJSON = """
    {"id":"item-1","libraryId":"lib-1","addedAt":1796954499233,"updatedAt":1796954499233,
     "media":{"id":"m1","metadata":{"title":"测试书B","subtitle":null,"authorName":"某作者",
     "authorNameLF":"","narratorName":"","seriesName":"某系列","genres":[],
     "publishedYear":null,"description":null},
     "coverPath":null,"tags":[],"numTracks":1,"numAudioFiles":1,"numChapters":3,
     "duration":90,"size":796470}}
    """

    private let detailJSON = """
    {"id":"item-1","libraryId":"lib-1",
     "media":{"id":"m1","metadata":{"title":"测试书A","subtitle":null,
     "authors":[{"id":"a1","name":"测试作者"}],"narrators":[],"series":[],
     "genres":["有声书"],"publishedYear":"2024","description":"简介","publisher":null,"language":null},
     "coverPath":"/data/cover.jpg","duration":90.12,
     "chapters":[{"id":0,"start":0,"end":30.04,"title":"第1章"},
                 {"id":1,"start":30.04,"end":60.08,"title":"第2章"}],
     "audioFiles":[{"index":1,"ino":"201271","duration":30.04,"mimeType":"audio/mpeg","codec":"mp3"}]}}
    """

    func testListItemDecodesFlatMetadata() throws {
        let item = try JSONDecoder().decode(ABSBookListItem.self, from: Data(listItemJSON.utf8))
        XCTAssertEqual(item.title, "测试书B")
        XCTAssertEqual(item.authorName, "某作者")
        XCTAssertEqual(item.narratorName, "")
        XCTAssertEqual(item.media.numChapters, 3)
        XCTAssertEqual(item.media.duration, 90)
        XCTAssertFalse(item.hasCover)
        XCTAssertNil(item.progressLastUpdate)
    }

    func testDetailDecodesArrayMetadata() throws {
        let detail = try JSONDecoder().decode(ABSBookDetail.self, from: Data(detailJSON.utf8))
        XCTAssertEqual(detail.title, "测试书A")
        XCTAssertEqual(detail.authorText, "测试作者")
        // narrators 为空数组是常态（ID3 artist 进 authors），不能崩
        XCTAssertEqual(detail.narratorText, "")
        XCTAssertEqual(detail.media.chapters.count, 2)
        XCTAssertEqual(detail.media.chapters[1].start, 30.04, accuracy: 0.001)
        XCTAssertEqual(detail.media.audioFiles.first?.ino, "201271")
        XCTAssertTrue(detail.hasCover)
    }

    func testDetailMissingChaptersDefaultsEmpty() throws {
        let json = """
        {"id":"i","libraryId":"l","media":{"metadata":{"title":"无章节书"},
        "coverPath":null,"duration":45}}
        """
        let detail = try JSONDecoder().decode(ABSBookDetail.self, from: Data(json.utf8))
        XCTAssertTrue(detail.media.chapters.isEmpty)
        XCTAssertTrue(detail.media.audioFiles.isEmpty)
        XCTAssertEqual(detail.totalDuration, 45)
    }

    func testPlaySessionDecodes() throws {
        let json = """
        {"id":"sess-1","libraryItemId":"item-1","playMethod":0,"duration":90.12,
         "currentTime":45,"startTime":45,
         "audioTracks":[{"index":1,"startOffset":0,"duration":30.04,"title":"第1章",
         "contentUrl":"/api/items/item-1/file/201271","mimeType":"audio/mpeg"}],
         "chapters":[{"id":0,"start":0,"end":30.04,"title":"第1章"}]}
        """
        let session = try JSONDecoder().decode(ABSPlaySession.self, from: Data(json.utf8))
        XCTAssertEqual(session.currentTime, 45)
        XCTAssertFalse(session.isTranscoded)
        XCTAssertEqual(session.audioTracks.first?.contentUrl, "/api/items/item-1/file/201271")
    }

    func testTranscodedSessionFlag() throws {
        let json = """
        {"id":"s","libraryItemId":"i","playMethod":2,"duration":45,"currentTime":0,"startTime":0,
         "audioTracks":[{"index":1,"startOffset":0,"duration":45,"title":null,
         "contentUrl":"/hls/s/output.m3u8","mimeType":"application/vnd.apple.mpegurl"}],
         "chapters":[]}
        """
        let session = try JSONDecoder().decode(ABSPlaySession.self, from: Data(json.utf8))
        XCTAssertTrue(session.isTranscoded)
    }

    // MARK: - 断点口径

    func testResumeTakesMax() {
        let progress = ABSProgress(libraryItemId: "i", duration: 90, progress: 0.5,
                                   currentTime: 45, isFinished: false, lastUpdate: nil)
        XCTAssertEqual(ABSResume.startTime(playCurrentTime: 45, serverProgress: progress), 45)
        // 探针异常：play 返回 0 但服务端存了 45
        XCTAssertEqual(ABSResume.startTime(playCurrentTime: 0, serverProgress: progress), 45)
        XCTAssertEqual(ABSResume.startTime(playCurrentTime: 30, serverProgress: progress), 45)
        XCTAssertEqual(ABSResume.startTime(playCurrentTime: 0, serverProgress: nil), 0)
    }

    func testResumeFinishedRestarts() {
        let finished = ABSProgress(libraryItemId: "i", duration: 90, progress: 1,
                                   currentTime: 90, isFinished: true, lastUpdate: nil)
        XCTAssertEqual(ABSResume.startTime(playCurrentTime: 0, serverProgress: finished), 0)
        XCTAssertEqual(ABSResume.startTime(playCurrentTime: 90, serverProgress: finished), 0)
    }

    // MARK: - 真实书库的野形状（3.8 回归：探针书 narrators 全空，坑没暴露）

    func testDetailNarratorsAreStrings() throws {
        // ABS 详情里 narrators 是字符串数组，不是 {id,name} 对象数组
        let json = """
        {"id":"i1","libraryId":"l1","media":{
          "metadata":{"title":"书","authors":[{"id":"a1","name":"作者"}],
                      "narrators":["演播者甲","演播者乙"],
                      "series":[{"id":"s1","name":"系列","sequence":2}],
                      "publishedYear":2020,"genres":["小说"]},
          "duration":3600,
          "chapters":[{"id":0,"start":0,"end":1800,"title":"一"},{"start":1800,"end":3600}],
          "audioFiles":[{"index":1,"ino":"123","duration":3600}]
        }}
        """
        let detail = try JSONDecoder().decode(ABSBookDetail.self, from: Data(json.utf8))
        XCTAssertEqual(detail.narratorText, "演播者甲、演播者乙")
        XCTAssertEqual(detail.authorText, "作者")
        XCTAssertEqual(detail.media.metadata.series.first?.sequence, "2")
        XCTAssertEqual(detail.media.metadata.publishedYear, "2020")
        XCTAssertEqual(detail.media.chapters.count, 2)
        XCTAssertEqual(detail.media.chapters[1].title, "")
    }

    func testDetailMissingOptionalFields() throws {
        let json = """
        {"id":"i2","libraryId":"l1","media":{"metadata":{"authors":[{"name":"无 id 作者"}]}}}
        """
        let detail = try JSONDecoder().decode(ABSBookDetail.self, from: Data(json.utf8))
        XCTAssertEqual(detail.title, "未命名")
        XCTAssertEqual(detail.authorText, "无 id 作者")
        XCTAssertTrue(detail.media.chapters.isEmpty)
        XCTAssertEqual(detail.totalDuration, 0)
    }

    func testDecodeDetailNamesTheField() {
        struct Probe: Decodable { let narrators: [String] }
        do {
            _ = try JSONDecoder().decode(Probe.self, from: Data("{\"narrators\":[{\"id\":\"x\"}]}".utf8))
            XCTFail("应抛错")
        } catch {
            XCTAssertTrue(ABSClient.decodeDetail(error).contains("narrators"))
        }
    }

    // MARK: - 详情页展示口径

    func testTotalDurationFallsBackToChapterSum() throws {
        let json = """
        {"id":"i","libraryId":"l","media":{"metadata":{"title":"零时长书"},
        "coverPath":null,"duration":0,
        "chapters":[{"id":0,"start":0,"end":30,"title":"第1章"},
                    {"id":1,"start":30,"end":75,"title":"第2章"}]}}
        """
        let detail = try JSONDecoder().decode(ABSBookDetail.self, from: Data(json.utf8))
        XCTAssertEqual(detail.totalDuration, 75, accuracy: 0.001)
    }

    func testCleanDescriptionDecodesEntitiesAndTags() {
        let raw = "&gt;&gt;好听 &amp; 燃<br>第二行<p>新段落</p><p>再一段</p>"
        XCTAssertEqual(
            ListenBookDetailView.cleanDescription(raw),
            ">>好听 & 燃\n第二行\n\n新段落\n\n再一段")
    }

    func testProgressChapterIndex() {
        let chapters = [
            ABSChapter(id: 0, start: 0, end: 100, title: "第1章"),
            ABSChapter(id: 1, start: 100, end: 250, title: "第2章"),
            ABSChapter(id: 2, start: 260, end: 400, title: "第3章"),
        ]
        func progress(_ time: Double, finished: Bool = false) -> ABSProgress {
            ABSProgress(libraryItemId: "b", duration: 400, progress: time / 400,
                        currentTime: time, isFinished: finished, lastUpdate: nil)
        }
        XCTAssertEqual(
            ListenBookDetailView.progressChapterIndex(
                progress: progress(50), chapters: chapters), 0)
        // 落在章界/缝隙归下一章，与引擎口径一致
        XCTAssertEqual(
            ListenBookDetailView.progressChapterIndex(
                progress: progress(100), chapters: chapters), 1)
        XCTAssertEqual(
            ListenBookDetailView.progressChapterIndex(
                progress: progress(255), chapters: chapters), 2)
        // 超出末章归末章
        XCTAssertEqual(
            ListenBookDetailView.progressChapterIndex(
                progress: progress(999), chapters: chapters), 2)
        // 未开始/已听完/无进度不定位
        XCTAssertNil(ListenBookDetailView.progressChapterIndex(
            progress: progress(0), chapters: chapters))
        XCTAssertNil(ListenBookDetailView.progressChapterIndex(
            progress: progress(400, finished: true), chapters: chapters))
        XCTAssertNil(ListenBookDetailView.progressChapterIndex(
            progress: nil, chapters: chapters))
        XCTAssertNil(ListenBookDetailView.progressChapterIndex(
            progress: progress(50), chapters: []))
    }

    // MARK: - 首页快照缓存往返

    func testHomeCacheSnapshotRoundTrip() throws {
        let item = ABSBookListItem(
            id: "b1", libraryId: "l1",
            media: .init(metadata: .init(
                title: "剑来", subtitle: nil, authorName: "烽火戏诸侯",
                narratorName: nil, seriesName: nil, publishedYear: "2020",
                description: nil),
                coverPath: "/covers/b1.jpg", duration: 3600,
                numChapters: 10, numAudioFiles: 10, size: 123),
            addedAt: 1, updatedAt: 2, progressLastUpdate: nil)
        let snapshot = ListenHomeCache.Snapshot(
            libraries: [ABSLibrary(id: "l1", name: "有声书", mediaType: "book", displayOrder: 1)],
            inProgress: [.init(item: item, progress: ABSProgress(
                libraryItemId: "b1", duration: 3600, progress: 0.5,
                currentTime: 1800, isFinished: false, lastUpdate: 3))],
            pages: ["l1": .init(items: [item], total: 1)])
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(ListenHomeCache.Snapshot.self, from: data)
        XCTAssertEqual(decoded.libraries.first?.name, "有声书")
        XCTAssertEqual(decoded.inProgress.first?.item.title, "剑来")
        XCTAssertEqual(decoded.inProgress.first?.progress?.currentTime, 1800)
        XCTAssertEqual(decoded.pages["l1"]?.items.first?.authorName, "烽火戏诸侯")
        XCTAssertEqual(decoded.pages["l1"]?.total, 1)
    }

    // MARK: - 认证恢复顺序

    func testAuthRecoveryOrder() {
        XCTAssertEqual(ABSClient.recovery(afterUnauthorizedCount: 1), .refresh)
        XCTAssertEqual(ABSClient.recovery(afterUnauthorizedCount: 2), .relogin)
        XCTAssertEqual(ABSClient.recovery(afterUnauthorizedCount: 3), .giveUp)
        XCTAssertEqual(ABSClient.recovery(afterUnauthorizedCount: 9), .giveUp)
    }

    // MARK: - URL 拼装

    func testStreamURLAppendsToken() {
        let client = ABSClient(base: URL(string: "https://abs.example.com/")!)
        client.legacyToken = "tok123"
        XCTAssertEqual(client.streamURL(contentUrl: "/api/items/i/file/1")?.absoluteString,
                       "https://abs.example.com/api/items/i/file/1?token=tok123")
        XCTAssertEqual(client.coverURL(itemId: "i")?.absoluteString,
                       "https://abs.example.com/api/items/i/cover?token=tok123")
    }
}
