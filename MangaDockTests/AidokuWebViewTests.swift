import XCTest
@testable import MangaDock

/// 二期 P5：webview + CF 纯逻辑（检测、cookie 编解码/回灌、
/// 决策、eval 结果转换、数据存储标识、web 登录编码）。
/// 真 WKWebView 加载/过验证只能真机验，这里不碰。
final class AidokuWebViewTests: XCTestCase {

    // MARK: CF 挑战页检测

    func testChallengeByMitigatedHeader() {
        XCTAssertTrue(AidokuCloudflareDetector.isChallenge(
            statusCode: 403,
            headers: ["cf-mitigated": "challenge"],
            body: Data()))
        // 头名大小写不敏感
        XCTAssertTrue(AidokuCloudflareDetector.isChallenge(
            statusCode: 503,
            headers: ["CF-Mitigated": "challenge"],
            body: Data()))
    }

    func testChallengeByStatusAndMarker() {
        let page = Data(
            "<title>Just a moment...</title><script src=\"/cdn-cgi/challenge-platform/x\"></script>".utf8)
        XCTAssertTrue(AidokuCloudflareDetector.isChallenge(
            statusCode: 403, headers: [:], body: page))
        XCTAssertTrue(AidokuCloudflareDetector.isChallenge(
            statusCode: 503, headers: [:], body: page))
    }

    func testNormalPagesAreNotChallenges() {
        // 200 正常页即使提到 Cloudflare 也不误判
        let page = Data(
            "<p>Powered by Cloudflare, just a moment of your time</p>".utf8)
        XCTAssertFalse(AidokuCloudflareDetector.isChallenge(
            statusCode: 200, headers: [:], body: page))
        // 403 但无挑战标记（普通拒绝）不弹验证
        XCTAssertFalse(AidokuCloudflareDetector.isChallenge(
            statusCode: 403, headers: [:],
            body: Data("Forbidden".utf8)))
        // 强标记任何状态码都判（自定义挑战页 200）
        XCTAssertTrue(AidokuCloudflareDetector.isChallenge(
            statusCode: 200, headers: [:],
            body: Data("<title>请完成验证</title>".utf8)))
    }

    // MARK: 弹窗决策

    func testChallengePolicy() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(AidokuChallengePolicy.shouldPresent(
            isChallenge: true, alreadyRetried: false,
            lastCancelledAt: nil, now: now))
        XCTAssertFalse(AidokuChallengePolicy.shouldPresent(
            isChallenge: false, alreadyRetried: false,
            lastCancelledAt: nil, now: now))
        // 已重试过不再弹（防循环）
        XCTAssertFalse(AidokuChallengePolicy.shouldPresent(
            isChallenge: true, alreadyRetried: true,
            lastCancelledAt: nil, now: now))
        // 取消冷却内不弹，冷却后恢复
        XCTAssertFalse(AidokuChallengePolicy.shouldPresent(
            isChallenge: true, alreadyRetried: false,
            lastCancelledAt: now.addingTimeInterval(-30), now: now))
        XCTAssertTrue(AidokuChallengePolicy.shouldPresent(
            isChallenge: true, alreadyRetried: false,
            lastCancelledAt: now.addingTimeInterval(-121), now: now))
    }

    // MARK: Cookie postcard 编码

    func testCookieListPostcardGolden() {
        // Vec<Cookie>：count + 每条 name/value/expires/domain/
        // path/secure/httpOnly，字段序照 aidoku-rs Cookie。
        let cookies = [
            AidokuCookieRecord(
                name: "cf_clearance", value: "abc",
                expiresDate: nil, domain: ".miwumh.com",
                path: "/", isSecure: true, isHTTPOnly: true),
        ]
        var expected = Data([1]) // count
        expected.append(Data([12] + Array("cf_clearance".utf8)))
        expected.append(Data([3] + Array("abc".utf8)))
        expected.append(0) // expires none
        expected.append(Data([11] + Array(".miwumh.com".utf8)))
        expected.append(Data([1] + Array("/".utf8)))
        expected.append(contentsOf: [1, 1]) // secure, httpOnly
        XCTAssertEqual(
            AidokuCookieRecord.encodeList(cookies), expected)
        XCTAssertEqual(
            AidokuCookieRecord.encodeList([]), Data([0]))
    }

    func testCookieExpiresZigzag() {
        // expires Some(1_700_000_000)：1 + zigzag varint。
        // zigzag(1700000000) = 3400000000 = 0xCAA7E200，
        // varint LE 7 位：80 C4 9F D5 0C。
        let cookies = [
            AidokuCookieRecord(
                name: "a", value: "b", expiresDate: 1_700_000_000,
                domain: "x.com", path: "/",
                isSecure: false, isHTTPOnly: false),
        ]
        let data = AidokuCookieRecord.encodeList(cookies)
        XCTAssertTrue(data.contains(
            Data([1, 0x80, 0xC4, 0x9F, 0xD5, 0x0C])))
    }

    // MARK: Cookie 回灌映射

    func testCookieRecordToHTTPCookie() {
        let record = AidokuCookieRecord(
            name: "cf_clearance", value: "xyz",
            expiresDate: 1_800_000_000, domain: ".miwumh.com",
            path: "/", isSecure: true, isHTTPOnly: true)
        let cookie = record.makeHTTPCookie()
        XCTAssertEqual(cookie?.name, "cf_clearance")
        XCTAssertEqual(cookie?.value, "xyz")
        XCTAssertEqual(cookie?.domain, ".miwumh.com")
        XCTAssertEqual(cookie?.isSecure, true)
        XCTAssertEqual(
            cookie?.expiresDate?.timeIntervalSince1970,
            1_800_000_000)
        // 空名/空域名不回灌
        XCTAssertNil(AidokuCookieRecord(
            name: "", value: "v", expiresDate: nil,
            domain: "x.com", path: "/",
            isSecure: false, isHTTPOnly: false).makeHTTPCookie())
    }

    func testSyncCookiesIntoStorage() {
        // 独立 HTTPCookieStorage 存不回 cookie（CI 实测），
        // 回灌走手动 Cookie 头注入。
        let records = [
            AidokuCookieRecord(
                name: "cf_clearance", value: "tok",
                expiresDate: nil, domain: ".miwumh.com",
                path: "/", isSecure: true, isHTTPOnly: true),
        ]
        XCTAssertEqual(
            AidokuWebViewBridge.cookieHeader(
                records, forHost: "miwumh.com"),
            "cf_clearance=tok")
        XCTAssertNil(
            AidokuWebViewBridge.cookieHeader(
                records, forHost: "example.com"))
    }

    func testHasClearanceDomainMatching() {
        let cookies = [
            AidokuCookieRecord(
                name: "cf_clearance", value: "t",
                expiresDate: nil, domain: ".miwumh.com",
                path: "/", isSecure: true, isHTTPOnly: true),
        ]
        XCTAssertTrue(AidokuCookieRecord.hasClearance(
            cookies, forHost: "miwumh.com"))
        XCTAssertTrue(AidokuCookieRecord.hasClearance(
            cookies, forHost: "www.miwumh.com"))
        XCTAssertFalse(AidokuCookieRecord.hasClearance(
            cookies, forHost: "evilmiwumh.com"))
        XCTAssertFalse(AidokuCookieRecord.hasClearance(
            [], forHost: "miwumh.com"))
    }

    // MARK: eval 结果转换

    func testEvalResultStringify() {
        XCTAssertEqual(
            AidokuWebViewEvalResult.stringify(nil), "null")
        XCTAssertEqual(
            AidokuWebViewEvalResult.stringify(NSNull()), "null")
        XCTAssertEqual(
            AidokuWebViewEvalResult.stringify("hi"), "hi")
        XCTAssertEqual(
            AidokuWebViewEvalResult.stringify(
                NSNumber(value: true)), "true")
        XCTAssertEqual(
            AidokuWebViewEvalResult.stringify(
                NSNumber(value: 42)), "42")
        XCTAssertEqual(
            AidokuWebViewEvalResult.stringify(
                NSNumber(value: 1.5)), "1.5")
        XCTAssertEqual(
            AidokuWebViewEvalResult.stringify(
                ["a", NSNumber(value: 1)] as [Any]), "a,1")
        XCTAssertEqual(
            AidokuWebViewEvalResult.stringify(
                ["k": "v"] as [String: Any]), "[object Object]")
    }

    // MARK: 数据存储标识

    func testDataStoreIDStableAndIsolated() {
        let first = AidokuWebViewDataStoreID.uuid(
            forSourceID: "zh.miwumh")
        let again = AidokuWebViewDataStoreID.uuid(
            forSourceID: "zh.miwumh")
        let other = AidokuWebViewDataStoreID.uuid(
            forSourceID: "zh.baozimanhua")
        XCTAssertEqual(first, again)
        XCTAssertNotEqual(first, other)
    }

    // MARK: web 登录编码

    func testWebLoginCookieEncodingSorted() {
        let encoded = AidokuWebLoginCodec.encodeCookies(
            ["b": "2", "a": "1"])
        // keys: ["a","b"]，values: ["1","2"]（排序后对齐）
        XCTAssertEqual(encoded.keys,
                       Data([2, 1] + Array("a".utf8)
                            + [1] + Array("b".utf8)))
        XCTAssertEqual(encoded.values,
                       Data([2, 1] + Array("1".utf8)
                            + [1] + Array("2".utf8)))
        let empty = AidokuWebLoginCodec.encodeCookies([:])
        XCTAssertEqual(empty.keys, Data([0]))
        XCTAssertEqual(empty.values, Data([0]))
    }

    func testWebLoginUnimplementedDetection() {
        XCTAssertTrue(AidokuWebLoginCodec.isUnimplemented(
            errorDescription: "handle_web_login not found"))
        XCTAssertTrue(AidokuWebLoginCodec.isUnimplemented(
            errorDescription: "图源返回错误码 -2"))
        XCTAssertFalse(AidokuWebLoginCodec.isUnimplemented(
            errorDescription: "账号被封"))
    }

    func testWebLoginSettingItem() throws {
        let json = Data("""
            [{"type":"login","key":"cloudflare","method":"web",
              "url":"https://miwumh.com/login"}]
            """.utf8)
        let items = AidokuSettingItem.parse(json)
        XCTAssertEqual(items.count, 1)
        XCTAssertTrue(items[0].isWebLogin)
        XCTAssertFalse(items[0].isBasicLogin)
    }
}
