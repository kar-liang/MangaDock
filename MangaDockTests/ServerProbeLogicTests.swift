import XCTest
@testable import MangaDock

/// 服务器探测与添加页的纯逻辑（3.6）：
/// - 探测退避间隔：算错了要么连环撞服务器，要么红了半天不复检；
/// - 401/403 识别：熔断靠它，认错了密码失效时会反复撞封锁计数；
/// - 地址拆分：添加页粘贴自动拆分和编辑载入都靠它。
final class ServerProbeLogicTests: XCTestCase {

    // MARK: - 退避间隔

    func testProbeInterval() {
        XCTAssertEqual(ServerStatusStore.probeInterval(failureStreak: 0), 300)
        XCTAssertEqual(ServerStatusStore.probeInterval(failureStreak: 1), 60)
        XCTAssertEqual(ServerStatusStore.probeInterval(failureStreak: 2), 120)
        XCTAssertEqual(ServerStatusStore.probeInterval(failureStreak: 3), 240)
        XCTAssertEqual(ServerStatusStore.probeInterval(failureStreak: 4), 480)
        XCTAssertEqual(ServerStatusStore.probeInterval(failureStreak: 5), 900)
        XCTAssertEqual(ServerStatusStore.probeInterval(failureStreak: 20), 900)
    }

    // MARK: - 凭据错误识别

    func testIsAuthError() {
        XCTAssertTrue(AppStore.isAuthError(WebDAVError.badStatus(401)))
        XCTAssertTrue(AppStore.isAuthError(WebDAVError.badStatus(403)))
        XCTAssertFalse(AppStore.isAuthError(WebDAVError.badStatus(404)))
        XCTAssertFalse(AppStore.isAuthError(WebDAVError.badStatus(500)))
        XCTAssertFalse(AppStore.isAuthError(WebDAVError.emptyResponse))

        XCTAssertTrue(AppStore.isAuthError(KomgaError.status(401)))
        XCTAssertTrue(AppStore.isAuthError(KomgaError.status(403)))
        XCTAssertFalse(AppStore.isAuthError(KomgaError.status(404)))
        XCTAssertFalse(AppStore.isAuthError(KomgaError.badResponse))

        XCTAssertFalse(AppStore.isAuthError(URLError(.timedOut)))
        XCTAssertFalse(AppStore.isAuthError(URLError(.cannotConnectToHost)))
    }

    // MARK: - 地址拆分

    func testSplitFullURL() {
        let parts = AddServerView.split("http://192.168.1.10:5005/dav/Comics")
        XCTAssertFalse(parts.secure)
        XCTAssertEqual(parts.host, "192.168.1.10")
        XCTAssertEqual(parts.port, "5005")
        XCTAssertEqual(parts.path, "/dav/Comics")
    }

    func testSplitHTTPSNoPort() {
        let parts = AddServerView.split("https://komga.example.com")
        XCTAssertTrue(parts.secure)
        XCTAssertEqual(parts.host, "komga.example.com")
        XCTAssertEqual(parts.port, "")
        XCTAssertEqual(parts.path, "")
    }

    func testSplitNoScheme() {
        // 旧存档可能是没 scheme 的写法
        let parts = AddServerView.split("192.168.1.10:5006/dav")
        XCTAssertFalse(parts.secure)
        XCTAssertEqual(parts.host, "192.168.1.10")
        XCTAssertEqual(parts.port, "5006")
        XCTAssertEqual(parts.path, "/dav")
    }

    func testSplitSubpath() {
        let parts = AddServerView.split("https://example.com:8443/komga")
        XCTAssertTrue(parts.secure)
        XCTAssertEqual(parts.host, "example.com")
        XCTAssertEqual(parts.port, "8443")
        XCTAssertEqual(parts.path, "/komga")
    }

    // MARK: - 连接诊断地址构造

    func testDiagnosticsWithScheme() {
        // 诊断标着 HTTPS 的两项必须真探 https：添加页填的是 http 地址时，
        // 换 scheme 后主机/端口/路径保持不变（3.39 修：此前三项探的全是 http）
        let http = URL(string: "http://100.88.56.30:5005/dav")!
        XCTAssertEqual(NetDiagnostics.withScheme(http, "https")?.absoluteString,
                       "https://100.88.56.30:5005/dav")
        XCTAssertEqual(NetDiagnostics.withScheme(http, "http")?.absoluteString,
                       "http://100.88.56.30:5005/dav")
        let https = URL(string: "https://example.com:8443/komga")!
        XCTAssertEqual(NetDiagnostics.withScheme(https, "http")?.absoluteString,
                       "http://example.com:8443/komga")
    }

    func testDiagnosticsNormalize() {
        XCTAssertEqual(NetDiagnostics.normalize("192.168.1.10:5005")?.absoluteString,
                       "https://192.168.1.10:5005")
        XCTAssertEqual(NetDiagnostics.normalize("http://192.168.1.10:5005/")?.absoluteString,
                       "http://192.168.1.10:5005")
        XCTAssertNil(NetDiagnostics.normalize("  "))
    }
}
