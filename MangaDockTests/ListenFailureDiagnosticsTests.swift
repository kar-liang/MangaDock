import XCTest
@testable import MangaDock

/// 播放失败诊断纯逻辑：日志脱敏与 404 识别（2026-12-14 真机
/// 直链 404 只剩一句英文时补的）。
final class ListenFailureDiagnosticsTests: XCTestCase {

    func testSanitizedKeepsPathDropsTokenValue() {
        let url = URL(string: "https://abs.example.com:8443/api/items/abc-123/file/201271?token=SECRETVALUE")!
        let text = ListenFailureDiagnostics.sanitized(url)
        XCTAssertEqual(text, "https://abs.example.com:8443/api/items/abc-123/file/201271?token=<11>")
        XCTAssertFalse(text.contains("SECRETVALUE"))
    }

    func testSanitizedHLSKeepsParamNamesOnly() {
        let url = URL(string: "http://192.168.1.10:3333/hls/sess/00001.ts?token=abc&x=1")!
        let text = ListenFailureDiagnostics.sanitized(url)
        XCTAssertEqual(text, "http://192.168.1.10:3333/hls/sess/00001.ts?token=<3>&x")
    }

    func testNotFoundByStatusCode() {
        XCTAssertTrue(ListenFailureDiagnostics.isNotFound(
            statusCode: 404, errorDomain: "AVFoundationErrorDomain", errorCode: -11828,
            description: "The requested URL was not found on this server."))
    }

    func testNotFoundByDescription() {
        XCTAssertTrue(ListenFailureDiagnostics.isNotFound(
            statusCode: nil, errorDomain: "AVFoundationErrorDomain", errorCode: -11828,
            description: "The requested URL was not found on this server."))
    }

    func testNotFoundByURLError() {
        XCTAssertTrue(ListenFailureDiagnostics.isNotFound(
            statusCode: nil, errorDomain: NSURLErrorDomain, errorCode: NSURLErrorFileDoesNotExist,
            description: "文件不存在"))
    }

    func testOtherFailuresAreNotNotFound() {
        XCTAssertFalse(ListenFailureDiagnostics.isNotFound(
            statusCode: 500, errorDomain: "AVFoundationErrorDomain", errorCode: -11828,
            description: "服务器内部错误"))
        XCTAssertFalse(ListenFailureDiagnostics.isNotFound(
            statusCode: nil, errorDomain: NSURLErrorDomain, errorCode: NSURLErrorTimedOut,
            description: "请求超时"))
    }

    func testUserMessagesAreChinese() {
        XCTAssertTrue(ListenFailureDiagnostics.userMessage(notFound: true, transcoded: true)
            .contains("404"))
        XCTAssertTrue(ListenFailureDiagnostics.userMessage(notFound: true, transcoded: true)
            .contains("网页端"))
        XCTAssertEqual(ListenFailureDiagnostics.userMessage(notFound: false, transcoded: false),
                       "载入音频失败，请重试")
    }
}
