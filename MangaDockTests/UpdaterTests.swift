import XCTest
@testable import MangaDock

/// GitHub Release 更新（3.6）：版本比较算错 = 永远查不到新版或反复提示；
/// Release 解析错 = 下载地址拿不到。这些都是纯函数，钉死。
final class UpdaterTests: XCTestCase {

    // MARK: - 版本比较

    func testVersionCompareBasic() {
        XCTAssertTrue(Updater.isNewerVersion("3.6", than: "3.5"))
        XCTAssertFalse(Updater.isNewerVersion("3.5", than: "3.6"))
        XCTAssertFalse(Updater.isNewerVersion("3.5", than: "3.5"))
    }

    func testVersionCompareNumericSegments() {
        // 按段比数值，不是字符串比：3.10 > 3.9
        XCTAssertTrue(Updater.isNewerVersion("3.10", than: "3.9"))
        XCTAssertTrue(Updater.isNewerVersion("3.5.1", than: "3.5"))
        XCTAssertFalse(Updater.isNewerVersion("3.5", than: "3.5.1"))
        XCTAssertTrue(Updater.isNewerVersion("4.0", than: "3.99"))
    }

    func testVersionComparePrefixesAndSuffixes() {
        XCTAssertTrue(Updater.isNewerVersion("v3.6", than: "3.5"))
        XCTAssertFalse(Updater.isNewerVersion("v3.5", than: "3.5"))
        XCTAssertTrue(Updater.isNewerVersion("3.6-beta", than: "3.5"))
    }

    func testVersionSegments() {
        XCTAssertEqual(Updater.versionSegments("v3.10"), [3, 10])
        XCTAssertEqual(Updater.versionSegments("3.5.1"), [3, 5, 1])
        XCTAssertEqual(Updater.versionSegments("3.6-beta"), [3, 6])
    }

    // MARK: - Release 解析

    private func releaseJSON(tag: String = "v3.6",
                             assets: String = """
                             [{"name":"MangaDock.ipa",
                               "browser_download_url":"https://github.com/kar-liang/MangaDock/releases/download/v3.6/MangaDock.ipa",
                               "size":19327360,
                               "digest":"sha256:ABCDEF0123"}]
                             """,
                             body: String = "更新内容\\n\\n---\\n\\n**安装**：下载 IPA 后自签") -> Data {
        Data("""
        {"tag_name":"\(tag)",
         "html_url":"https://github.com/kar-liang/MangaDock/releases/tag/\(tag)",
         "published_at":"2026-12-14T07:00:00Z",
         "body":"\(body)",
         "assets":\(assets)}
        """.utf8)
    }

    func testParseRelease() {
        let info = Updater.parseRelease(releaseJSON())
        XCTAssertEqual(info?.versionName, "3.6")
        XCTAssertEqual(info?.downloadURL,
                       "https://github.com/kar-liang/MangaDock/releases/download/v3.6/MangaDock.ipa")
        XCTAssertEqual(info?.size, 19327360)
        XCTAssertEqual(info?.sha256, "abcdef0123")
        XCTAssertNotNil(info?.publishedAt)
        // 尾部的安装提示被切掉，只留正文
        XCTAssertEqual(info?.notes, "更新内容")
    }

    func testParseReleasePicksIPAAsset() {
        let assets = """
        [{"name":"notes.txt","browser_download_url":"https://example.com/n.txt","size":10},
         {"name":"MangaDock.ipa","browser_download_url":"https://example.com/MangaDock.ipa","size":100}]
        """
        let info = Updater.parseRelease(releaseJSON(assets: assets))
        XCTAssertEqual(info?.downloadURL, "https://example.com/MangaDock.ipa")
        XCTAssertNil(info?.sha256)
    }

    func testParseReleaseRejectsGarbage() {
        XCTAssertNil(Updater.parseRelease(Data("not json".utf8)))
        XCTAssertNil(Updater.parseRelease(Data("{}".utf8)))
        // 没有 IPA 附件的 Release 不算可更新
        XCTAssertNil(Updater.parseRelease(releaseJSON(assets: "[]")))
    }

    // MARK: - 重定向兜底

    func testTagFromRedirectURL() {
        let url = URL(string: "https://github.com/kar-liang/MangaDock/releases/tag/v3.6")!
        XCTAssertEqual(Updater.tagFromRedirectURL(url), "v3.6")
        let noTag = URL(string: "https://github.com/kar-liang/MangaDock/releases")!
        XCTAssertNil(Updater.tagFromRedirectURL(noTag))
    }
}
