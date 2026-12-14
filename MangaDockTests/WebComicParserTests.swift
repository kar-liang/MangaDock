import XCTest
@testable import MangaDock

/// 在线漫画网页图片解析。3.1 修的 base64 数组站和日常 img 解析都在这儿锁住。
final class WebComicParserTests: XCTestCase {

    private let base = URL(string: "https://example.com/chapter/1")!

    func testPlainImgTags() {
        let html = """
        <html><body>
        <img src="https://cdn.example.com/p1.jpg">
        <img data-src="/img/p2.jpg" src="https://cdn.example.com/placeholder.jpg">
        </body></html>
        """
        let urls = WebComicParser.imageURLs(in: html, base: base)
        XCTAssertTrue(urls.contains(URL(string: "https://cdn.example.com/p1.jpg")!))
        // data-src 是懒加载的真实地址，相对地址要拼上 base 的域名
        XCTAssertTrue(urls.contains(URL(string: "https://example.com/img/p2.jpg")!))
    }

    func testSkipsChromeAndSmallImages() {
        let html = """
        <img src="https://cdn.example.com/logo.png">
        <img src="https://cdn.example.com/icon-close.png">
        <img width="16" height="16" src="https://cdn.example.com/tiny.jpg">
        <img src="https://cdn.example.com/real-page.jpg">
        """
        let urls = WebComicParser.imageURLs(in: html, base: base)
        XCTAssertEqual(urls, [URL(string: "https://cdn.example.com/real-page.jpg")!])
    }

    func testBase64ArraySite() {
        // manga18.club 型：正文没有 img，图片地址 base64 塞在 JS 数组里
        let html = """
        <script>var slides_p_path = ["aHR0cHM6Ly9jZG4uZXhhbXBsZS5jb20vcDEuanBn","aHR0cHM6Ly9jZG4uZXhhbXBsZS5jb20vcDIuanBn","aHR0cHM6Ly9jZG4uZXhhbXBsZS5jb20vcDMuanBn"];</script>
        """
        let urls = WebComicParser.imageURLs(in: html, base: base)
        XCTAssertEqual(urls.map(\.absoluteString), [
            "https://cdn.example.com/p1.jpg",
            "https://cdn.example.com/p2.jpg",
            "https://cdn.example.com/p3.jpg",
        ])
    }

    func testBase64ArrayIgnoredOnIndexPages() {
        // 目录页关掉 base64 路：推荐位小图不能被当成正文/封面
        let html = """
        <script>var x = ["aHR0cHM6Ly9jZG4uZXhhbXBsZS5jb20vcDEuanBn","aHR0cHM6Ly9jZG4uZXhhbXBsZS5jb20vcDIuanBn","aHR0cHM6Ly9jZG4uZXhhbXBsZS5jb20vcDMuanBn"];</script>
        <img src="https://cdn.example.com/cover.jpg">
        """
        let urls = WebComicParser.imageURLs(in: html, base: base, allowEncodedLists: false)
        XCTAssertEqual(urls, [URL(string: "https://cdn.example.com/cover.jpg")!])
    }

    func testDeduplicatesRepeatedImages() {
        let html = """
        <img src="https://cdn.example.com/p1.jpg">
        <img src="https://cdn.example.com/p1.jpg">
        """
        XCTAssertEqual(WebComicParser.imageURLs(in: html, base: base).count, 1)
    }

    func testNormalize() {
        XCTAssertEqual(WebComicParser.normalize("example.com/comic")?.absoluteString,
                       "https://example.com/comic")
        XCTAssertNil(WebComicParser.normalize("   "))
    }
}
