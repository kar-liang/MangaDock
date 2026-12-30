import Foundation
import UIKit
import WebKit

// MARK: - js.webview 全套 + Cloudflare 验证（二期 P5）
//
// 规格依据 aidoku-rs guest 侧 crates/lib/src/imports/js.rs：
// - webview_create() -> Rid（guest WebView 的 Drop 调 std.destroy）
// - webview_load(webview, request) -> FFIResult，request 是 net
//   请求描述符；guest 另有 wait_for_load，但 MIWU 只 import 了
//   create/load/eval/get_cookies 4 个，没有 wait，所以本宿主的
//   load 直接阻塞到加载完成（或 CF 验证完成/取消/超时）才返回，
//   源随后 eval/get_cookies 拿到的是已加载页面。
// - webview_eval(webview, ptr, len) -> 结果字符串描述符（裸
//   UTF-8，guest read_string_and_destroy），语义同 context_eval。
// - webview_get_cookies(webview) -> postcard Vec<Cookie> 描述符，
//   Cookie 字段序：name, value, expires_date: Option<i64>,
//   domain, path, is_secure, is_http_only。
// - 错误码 JsError：-1 MissingResult、-2 InvalidContext、
//   -3 InvalidString、-4 InvalidHandler、-5 InvalidRequest、
//   -6 InvalidRuleList、-7 FailedEncoding、-8 MissingCookie。
//   本阶段用到 -1/-2/-3/-5。
//
// 线程模型：源调用在串行 WASM 队列（后台线程）同步阻塞，
// WKWebView 只能在主线程。桥接方式与 net.send 一致：调用方
// 线程用信号量等，主线程异步干活后 signal。主线程永远不被
// 阻塞，所以不会死锁；若误在主线程调用，直接失败而不是挂死。
// 用户交互（过 CF 验证）有总超时与取消按钮，取消后调用方
// 拿到失败、源走自己的错误分支，串行队列随即释放。
//
// cookie/UA 一致性：cf_clearance 绑定 UA + IP。WebView 的
// customUserAgent 与 net session 的 User-Agent 用同一个
// AidokuHostContext.userAgent（源自己设的 UA 头在 net.send
// 里也会被覆盖成这个值，见 HostImports）；过验证后把
// WebView cookie store 的 cookie 回灌进该源 session 的
// HTTPCookieStorage，后续 net 请求自动带上。数据存储按源
// 隔离（WKWebsiteDataStore(forIdentifier:) 以 sourceID 派生
// 稳定 UUID），源之间读不到彼此的登录态，重启后 cf_clearance
// 还在（有效期内免重复验证）。

/// guest Cookie 的宿主镜像（postcard 字段序照 aidoku-rs）。
struct AidokuCookieRecord: Equatable, Codable {
    var name: String
    var value: String
    /// Unix 秒；nil = session cookie。
    var expiresDate: Int64?
    var domain: String
    var path: String
    var isSecure: Bool
    var isHTTPOnly: Bool

    init(name: String, value: String, expiresDate: Int64?,
         domain: String, path: String,
         isSecure: Bool, isHTTPOnly: Bool) {
        self.name = name
        self.value = value
        self.expiresDate = expiresDate
        self.domain = domain
        self.path = path
        self.isSecure = isSecure
        self.isHTTPOnly = isHTTPOnly
    }

    init(_ cookie: HTTPCookie) {
        name = cookie.name
        value = cookie.value
        expiresDate = cookie.expiresDate.map {
            Int64($0.timeIntervalSince1970)
        }
        domain = cookie.domain
        path = cookie.path.isEmpty ? "/" : cookie.path
        isSecure = cookie.isSecure
        isHTTPOnly = cookie.isHTTPOnly
    }

    /// 回灌 URLSession cookie 罐用。HTTPCookie 的 properties
    /// 没有公开的 HttpOnly 键（只能读 isHTTPOnly），回灌后
    /// 该标记丢失；对 URLSession 发请求无影响（照样带上），
    /// 只是 JS document.cookie 可见性不同，net 层没有 JS。
    func makeHTTPCookie() -> HTTPCookie? {
        guard !name.isEmpty, !domain.isEmpty else { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path.isEmpty ? "/" : path,
        ]
        // 无过期时间的 session cookie 在独立 HTTPCookieStorage
        // 里存不回（CI 实测 cookies(for:) 为空），给默认一年。
        properties[.expires] = Date(
            timeIntervalSince1970: TimeInterval(
                expiresDate ?? 1_893_456_000))
        if isSecure {
            properties[.secure] = "TRUE"
        }
        return HTTPCookie(properties: properties)
    }

    /// Vec<Cookie> 的 postcard 字节（webview_get_cookies 返回）。
    static func encodeList(_ cookies: [AidokuCookieRecord]) -> Data {
        var writer = PostcardWriter()
        writer.varint(UInt64(cookies.count))
        for cookie in cookies {
            writer.string(cookie.name)
            writer.string(cookie.value)
            if let expiresDate = cookie.expiresDate {
                writer.appendByte(1)
                writer.zigzag(expiresDate)
            } else {
                writer.appendByte(0)
            }
            writer.string(cookie.domain)
            writer.string(cookie.path)
            writer.boolean(cookie.isSecure)
            writer.boolean(cookie.isHTTPOnly)
        }
        return writer.data
    }

    /// 某域名下是否已有 cf_clearance（回灌/自动关窗判定）。
    static func hasClearance(_ cookies: [AidokuCookieRecord],
                             forHost host: String) -> Bool {
        cookies.contains {
            $0.name == "cf_clearance"
                && domainMatches(cookieDomain: $0.domain, host: host)
        }
    }

    static func domainMatches(cookieDomain: String,
                              host: String) -> Bool {
        let domain = cookieDomain.hasPrefix(".")
            ? String(cookieDomain.dropFirst()) : cookieDomain
        let loweredHost = host.lowercased()
        let loweredDomain = domain.lowercased()
        return loweredHost == loweredDomain
            || loweredHost.hasSuffix("." + loweredDomain)
    }
}

/// Cloudflare 挑战页检测（纯逻辑，可单测）。
/// 只认强信号，避免把正常页面里提到 Cloudflare 的文字误判：
/// cf-mitigated: challenge 头，或 403/503 + 挑战页特征标记。
enum AidokuCloudflareDetector {
    /// 强标记：任何状态码都算挑战（自定义挑战页 200 返回）。
    static let strongMarkers = [
        "challenge-platform",
        "cf-chl",
        "__cf_chl",
        "cdn-cgi/challenge",
        "请完成验证",
        "__gatekeeper",
        "challenge_required",
    ]
    /// 弱标记：只在 403/503 时算，防正常页文字误判。
    static let weakMarkers = [
        "just a moment",
        "attention required",
        "checking your browser",
    ]
    static var markers: [String] { strongMarkers + weakMarkers }

    static func isChallenge(statusCode: Int?,
                            headers: [String: String],
                            body: Data) -> Bool {
        for (key, value) in headers
        where key.caseInsensitiveCompare("cf-mitigated") == .orderedSame {
            if value.lowercased().contains("challenge") {
                return true
            }
        }
        let prefix = body.prefix(64 * 1024)
        guard let text = String(data: prefix, encoding: .utf8)?
            .lowercased() else { return false }
        if strongMarkers.contains(where: { text.contains($0) }) {
            return true
        }
        guard statusCode == 403 || statusCode == 503 else {
            return false
        }
        return weakMarkers.contains { text.contains($0) }
    }

    /// 页面内检测脚本：返回 "1" 表示当前 DOM 仍是挑战页。
    /// 标记与上面一致；CF 过验证后会整页跳转到目标页，
    /// 标记随之消失，轮询据此自动关窗。
    static let pageCheckScript = """
        (function(){var h=document.documentElement?\
        document.documentElement.outerHTML.slice(0,65536).toLowerCase():'';\
        var m=['challenge-platform','cf-chl','__cf_chl',\
        'cdn-cgi/challenge','just a moment','attention required',\
        'checking your browser','请完成验证','__gatekeeper','challenge_required'];\
        for(var i=0;i<m.length;i++){if(h.indexOf(m[i])>=0)return '1';}\
        return '0';})()
        """
}

/// net 命中 CF 时要不要弹 WebView 的决策（纯逻辑，可单测）。
enum AidokuChallengePolicy {
    /// 用户取消后同域名冷却时长：冷却内再命中只把挑战页
    /// 原样还给源，不反复弹窗打扰。
    static let cancelCooldown: TimeInterval = 120

    static func shouldPresent(isChallenge: Bool,
                              alreadyRetried: Bool,
                              lastCancelledAt: Date?,
                              now: Date) -> Bool {
        guard isChallenge, !alreadyRetried else { return false }
        if let lastCancelledAt,
           now.timeIntervalSince(lastCancelledAt) < cancelCooldown {
            return false
        }
        return true
    }
}

/// webview_eval 结果转字符串（纯逻辑，可单测）。
/// WKWebView evaluateJavaScript 把 JS 值桥成 Foundation 类型；
/// 转法对齐 context_eval 的 JS ToString 口径。
enum AidokuWebViewEvalResult {
    static func stringify(_ value: Any?) -> String {
        switch value {
        case nil, is NSNull:
            // evaluateJavaScript 对 undefined 返回 nil，
            // 与 null 无法区分，统一按 "null"（context_eval
            // 能区分 undefined，这里是平台限制，已在清单注明）。
            return "null"
        case let text as String:
            return text
        case let number as NSNumber:
            // Bool 桥过来也是 NSNumber，用 CF 类型区分。
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            let double = number.doubleValue
            if double == double.rounded(),
               abs(double) < 9_007_199_254_740_992 {
                return String(Int64(double))
            }
            return String(double)
        case let array as [Any]:
            return array.map { stringify($0) }.joined(separator: ",")
        default:
            return "[object Object]"
        }
    }
}

/// 按源隔离的 WebView 数据存储标识：sourceID 派生稳定 UUID
/// （FNV-1a 双路填充 16 字节），重启后还是同一个 store，
/// cf_clearance 得以保留；不同源互不可见。
enum AidokuWebViewDataStoreID {
    static func uuid(forSourceID sourceID: String) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        for round in 0..<2 {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
                ^ UInt64(round) &* 0x9e37_79b9_7f4a_7c15
            for byte in sourceID.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x0000_0100_0000_01b3
            }
            for index in 0..<8 {
                bytes[round * 8 + index] = UInt8(
                    truncatingIfNeeded: hash >> (index * 8))
            }
        }
        // 置 version/variant 位，满足 UUID 形态（不依赖随机性）。
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

/// 一个 guest WebView 的宿主桥。对象本身可在任意线程持有，
/// 内部 WKWebView 只在主线程创建/访问；所有阻塞方法都必须
/// 在后台线程调用（WASM 串行队列），主线程调用直接失败。
final class AidokuWebViewBridge {
    let sourceID: String
    private let userAgent: String

    // 以下只在主线程访问。
    private var webView: WKWebView?
    private var navigationDelegate: AidokuWebViewNavigationDelegate?
    private var presentedController: UIViewController?

    /// 清掉某源的 WebView 数据（CF 验证状态等），下次重新验证。
    @MainActor
    static func resetDataStore(sourceID: String) async {
        let store = WKWebsiteDataStore(
            forIdentifier: AidokuWebViewDataStoreID
                .uuid(forSourceID: sourceID))
        await store.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: .distantPast)
    }

    init(sourceID: String, userAgent: String) {
        self.sourceID = sourceID
        self.userAgent = userAgent
    }

    deinit {
        // descriptor 在 WASM 线程释放，WKWebView 的收尾回主线程，
        // 并把引用带过去在主线程释放。
        let view = webView
        let controller = presentedController
        if view != nil || controller != nil {
            DispatchQueue.main.async {
                view?.stopLoading()
                view?.removeFromSuperview()
                controller?.dismiss(animated: false)
                _ = view
            }
        }
    }

    // MARK: 阻塞 API（后台线程调用）

    /// 加载请求并阻塞到完成。命中 CF 挑战页时弹出 WebView
    /// 让用户过验证（自动检测通过后关窗），用户取消/超时
    /// 返回 false。forcePresent 用于 web 登录：直接呈现，
    /// 用户点「完成」或取消才返回。
    func loadBlocking(request: URLRequest,
                      forcePresent: Bool = false,
                      knownChallenge: Bool = false) -> Bool {
        guard !Thread.isMainThread else {
            AppLog.error(.aidoku,
                         "[\(sourceID)] webview_load 在主线程被调用，已拒绝")
            return false
        }
        let semaphore = DispatchSemaphore(value: 0)
        var succeeded = false
        DispatchQueue.main.async {
            self.loadOnMain(request: request,
                            forcePresent: forcePresent,
                            knownChallenge: knownChallenge) { result in
                succeeded = result
                semaphore.signal()
            }
        }
        // 后台加载 60 秒 + 用户过验证最长 5 分钟，留余量封顶。
        if semaphore.wait(timeout: .now() + 360) == .timedOut {
            AppLog.warn(.aidoku,
                        "[\(sourceID)] webview_load 超时，已放弃等待")
            DispatchQueue.main.async { self.webView?.stopLoading() }
            return false
        }
        return succeeded
    }

    /// 在已过验证的 WebView 内用 fetch 发请求（同源 cookie
    /// 自动带上）。cf_clearance 回灌 URLSession 仍被拦时
    /// （TLS 指纹差异），靠这条兜底。返回 (状态码, 正文)。
    private static let fetchLock = NSLock()

    func fetchBlocking(
        url: String, method: String,
        headers: [String: String], body: String?
    ) -> (Int, String)? {
        guard !Thread.isMainThread else { return nil }
        // 同一 WebView 并发 fetch/导航会互相干扰，串行化。
        Self.fetchLock.lock()
        defer { Self.fetchLock.unlock() }
        let semaphore = DispatchSemaphore(value: 0)
        var result: (Int, String)?
        DispatchQueue.main.async {
            let view = self.ensureWebView()
            let script = """
            const opts = {method: method, headers: headers,
                          credentials: 'include'};
            if (body !== null) opts.body = body;
            const r = await fetch(url, opts);
            return JSON.stringify(
                {status: r.status, body: await r.text()});
            """
            view.callAsyncJavaScript(
                script,
                arguments: ["url": url, "method": method,
                            "headers": headers,
                            "body": body as Any],
                in: nil, in: .page
            ) { outcome in
                if case .success(let value) = outcome,
                   let json = value as? String,
                   let data = json.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(
                       with: data) as? [String: Any],
                   let status = obj["status"] as? Int,
                   let text = obj["body"] as? String {
                    result = (status, text)
                }
                semaphore.signal()
            }
        }
        if semaphore.wait(timeout: .now() + 60) == .timedOut {
            return nil
        }
        return result
    }

    /// WebView 内 fetch 二进制（封面/页图），base64 回传。
    func fetchDataBlocking(url: String) -> Data? {
        guard !Thread.isMainThread else { return nil }
        Self.fetchLock.lock()
        defer { Self.fetchLock.unlock() }
        let semaphore = DispatchSemaphore(value: 0)
        var result: Data?
        DispatchQueue.main.async {
            let view = self.ensureWebView()
            let script = """
            const r = await fetch(url, {credentials: 'include'});
            if (!r.ok) return null;
            const buf = new Uint8Array(await r.arrayBuffer());
            let bin = '';
            for (let i = 0; i < buf.length; i += 32768) {
                bin += String.fromCharCode.apply(
                    null, buf.subarray(i, i + 32768));
            }
            return btoa(bin);
            """
            view.callAsyncJavaScript(
                script, arguments: ["url": url],
                in: nil, in: .page
            ) { outcome in
                if case .success(let value) = outcome,
                   let b64 = value as? String {
                    result = Data(base64Encoded: b64)
                }
                semaphore.signal()
            }
        }
        if semaphore.wait(timeout: .now() + 60) == .timedOut {
            return nil
        }
        return result
    }

    /// 页面内执行 JS 并阻塞取结果字符串；失败返回 nil。
    func evalBlocking(script: String) -> String? {
        guard !Thread.isMainThread else { return nil }
        let semaphore = DispatchSemaphore(value: 0)
        var result: String?
        DispatchQueue.main.async {
            let view = self.ensureWebView()
            view.evaluateJavaScript(script) { value, error in
                if let error {
                    AppLog.warn(
                        .aidoku,
                        "[\(self.sourceID)] webview_eval 失败：\(error.localizedDescription)")
                    result = nil
                } else {
                    result = AidokuWebViewEvalResult.stringify(value)
                }
                semaphore.signal()
            }
        }
        if semaphore.wait(timeout: .now() + 30) == .timedOut {
            AppLog.warn(.aidoku,
                        "[\(sourceID)] webview_eval 超时")
            return nil
        }
        return result
    }

    /// 取 WebView cookie store 全部 cookie（阻塞）。
    func cookiesBlocking() -> [AidokuCookieRecord] {
        guard !Thread.isMainThread else { return [] }
        let semaphore = DispatchSemaphore(value: 0)
        var records: [AidokuCookieRecord] = []
        DispatchQueue.main.async {
            let store = self.ensureWebView().configuration
                .websiteDataStore.httpCookieStore
            store.getAllCookies { cookies in
                records = cookies.map(AidokuCookieRecord.init)
                semaphore.signal()
            }
        }
        _ = semaphore.wait(timeout: .now() + 15)
        return records
    }

    /// 把 cookie 回灌进宿主 session 的 cookie 罐（任意线程）。
    static func syncCookies(_ records: [AidokuCookieRecord],
                            into storage: HTTPCookieStorage) {
        for record in records {
            guard let cookie = record.makeHTTPCookie() else {
                continue
            }
            // 独立 HTTPCookieStorage 上 setCookie 存不回
            // （CI 实测 cookies(for:) 为空），用带 URL 的
            // setCookies 明确归属域。
            let host = record.domain.hasPrefix(".")
                ? String(record.domain.dropFirst())
                : record.domain
            if let url = URL(string: "https://\(host)/") {
                storage.setCookies(
                    [cookie], for: url, mainDocumentURL: url)
            } else {
                storage.setCookie(cookie)
            }
        }
    }

    /// 手动 Cookie 头：独立 HTTPCookieStorage 存不回 cookie
    /// （CI 两轮实测），回灌改走宿主手动注入请求头。
    static func cookieHeader(
        _ records: [AidokuCookieRecord], forHost host: String
    ) -> String? {
        let pairs = records.filter {
            AidokuCookieRecord.domainMatches(cookieDomain: $0.domain, host: host)
        }.map { "\($0.name)=\($0.value)" }
        return pairs.isEmpty ? nil : pairs.joined(separator: "; ")
    }

    // MARK: 主线程实现

    private func ensureWebView() -> WKWebView {
        if let webView { return webView }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(
            forIdentifier: AidokuWebViewDataStoreID
                .uuid(forSourceID: sourceID))
        let view = WKWebView(frame: .zero, configuration: configuration)
        // UA 必须与 net session 一致，否则 cf_clearance 绑的
        // UA 对不上、回灌后照样被拦。
        view.customUserAgent = userAgent
        view.allowsBackForwardNavigationGestures = true
        webView = view
        return view
    }

    private func loadOnMain(request: URLRequest,
                            forcePresent: Bool,
                            knownChallenge: Bool = false,
                            completion: @escaping (Bool) -> Void) {
        let view = ensureWebView()
        if knownChallenge {
            // net 已确认挑战页：直接呈现等过验证，不再靠
            // 后台 DOM 检测（didFinish 可能落在中间页误判）。
            present(view: view, request: request,
                    waitForClearance: true,
                    completion: completion)
            return
        }
        if forcePresent {
            present(view: view, request: request,
                    waitForClearance: false,
                    completion: completion)
            return
        }
        // 先后台加载（guest 文档说 WebView 不展示给用户）；
        // 只有确认是 CF 挑战页才弹出来让用户过验证。
        let delegate = AidokuWebViewNavigationDelegate()
        navigationDelegate = delegate
        view.navigationDelegate = delegate
        var finished = false
        let finish: (Bool) -> Void = { result in
            guard !finished else { return }
            finished = true
            completion(result)
        }
        delegate.onFinish = { [weak self] success in
            guard let self else { finish(false); return }
            guard success else { finish(false); return }
            self.checkChallenge(view: view) { isChallenge in
                if isChallenge {
                    AppLog.breadcrumb(
                        .aidoku,
                        "[\(self.sourceID)] WebView 命中 CF 验证，弹出过验证")
                    // 页面已经在挑战页上，直接呈现现有 webView，
                    // 不重新 load（重载会重置验证进度）。
                    self.present(view: view, request: nil,
                                 waitForClearance: true,
                                 completion: finish)
                } else {
                    finish(true)
                }
            }
        }
        view.load(request)
        // 后台加载看门狗：60 秒没 finish 先查是不是卡在
        // CF 挑战页（不在视图层级时挑战 JS 可能不跑、
        // didFinish 也不来），是就直接弹出来过验证；
        // 不是才按失败收尾，避免源队列被无响应页面占住。
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
            guard !finished else { return }
            self.checkChallenge(view: view) { isChallenge in
                guard !finished else { return }
                if isChallenge {
                    self.present(view: view, request: nil,
                                 waitForClearance: true,
                                 completion: finish)
                } else {
                    view.stopLoading()
                    finish(false)
                }
            }
        }
    }

    private func checkChallenge(view: WKWebView,
                                completion: @escaping (Bool) -> Void) {
        view.evaluateJavaScript(
            AidokuCloudflareDetector.pageCheckScript) { value, _ in
            completion((value as? String) == "1")
        }
    }

    /// 呈现 WebView（顶层 presenter，不依赖具体页面挂载点）。
    /// waitForClearance 时轮询 cf_clearance + 页面标记，
    /// 通过后自动关窗；用户也可手动点「完成」/「取消」。
    private func present(view: WKWebView,
                         request: URLRequest?,
                         waitForClearance: Bool,
                         completion: @escaping (Bool) -> Void) {
        guard UIApplication.shared.applicationState == .active,
              let presenter = Self.topViewController() else {
            AppLog.warn(.aidoku,
                        "[\(sourceID)] App 不在前台或无 presenter，无法弹出验证")
            completion(false)
            return
        }
        let controller = AidokuWebViewPresentingController(
            webView: view,
            title: waitForClearance ? "完成验证" : "网页登录")
        presentedController = controller
        var finished = false
        var pollTimer: Timer?
        let finish: (Bool) -> Void = { [weak self] result in
            guard !finished else { return }
            finished = true
            pollTimer?.invalidate()
            pollTimer = nil
            controller.dismiss(animated: true)
            self?.presentedController = nil
            // webView 从呈现容器摘下，留给后续 eval/get_cookies。
            view.removeFromSuperview()
            completion(result)
        }
        controller.onDone = { finish(true) }
        controller.onCancel = { finish(false) }
        let navigation = UINavigationController(
            rootViewController: controller)
        navigation.modalPresentationStyle = .pageSheet
        presenter.present(navigation, animated: true)
        if let request {
            view.load(request)
        }
        if waitForClearance {
            let host = view.url?.host ?? request?.url?.host ?? ""
            pollTimer = Timer.scheduledTimer(
                withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self, !finished else { return }
                self.checkChallenge(view: view) { isChallenge in
                    guard !isChallenge, !finished else { return }
                    let store = view.configuration.websiteDataStore
                        .httpCookieStore
                    store.getAllCookies { cookies in
                        let records = cookies.map(
                            AidokuCookieRecord.init)
                        if host.isEmpty
                            || AidokuCookieRecord.hasClearance(
                                records, forHost: host) {
                            AppLog.breadcrumb(
                                .aidoku,
                                "[\(self.sourceID)] CF 验证已通过，自动关窗")
                            finish(true)
                        }
                    }
                }
            }
        }
        // 用户交互总超时 5 分钟：超时按取消收尾，释放源队列。
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
            if !finished {
                AppLog.warn(.aidoku,
                            "[\(self.sourceID)] 验证等待超时，已关窗")
                finish(false)
            }
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }
            .first { $0.isKeyWindow }
            ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

/// WKNavigationDelegate 的最小承接：didFinish/didFail 各报一次。
private final class AidokuWebViewNavigationDelegate:
    NSObject, WKNavigationDelegate {
    var onFinish: ((Bool) -> Void)?
    private var reported = false

    private func report(_ success: Bool) {
        guard !reported else { return }
        reported = true
        onFinish?(success)
    }

    func webView(_ webView: WKWebView,
                 didFinish navigation: WKNavigation!) {
        report(true)
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        // CF 挑战页的 JS 跳转可能触发 provisional 失败后重试，
        // 这里只报普通 didFail；provisional 失败交给看门狗/
        // 后续 didFinish，避免误杀正在过验证的加载。
        report(false)
    }
}

/// 呈现用容器：WebView 全屏 + 完成/取消按钮。
private final class AidokuWebViewPresentingController:
    UIViewController {
    var onDone: (() -> Void)?
    var onCancel: (() -> Void)?
    private let webView: WKWebView

    init(webView: WKWebView, title: String) {
        self.webView = webView
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "取消", style: .plain,
            target: self, action: #selector(cancelTapped))
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "完成", style: .done,
            target: self, action: #selector(doneTapped))
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(
                equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(
                equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(
                equalTo: view.bottomAnchor),
        ])
    }

    @objc private func doneTapped() { onDone?() }
    @objc private func cancelTapped() { onCancel?() }
}
