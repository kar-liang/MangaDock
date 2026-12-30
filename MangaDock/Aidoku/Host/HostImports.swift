import Foundation
import SwiftSoup

// MARK: - Host imports 实现
//
// 包子漫画用到的 import，语义与错误码照探针（probe.py）实现，
// 探针已用真实 .aix + 真实站点验证过。注册表是数据驱动的。
// 二期 P2 补齐 MIWU 40 个 import 的注册：net/html/std/env 实做，
// js 6 个先注册错误桩，缺注册会实例化失败。P4 实做其中
// context_create/context_eval（见 HostJS.swift），P5 实做
// webview 4 个 + CF 验证（见 HostWebView.swift）。
//
// 所有 import 都在源的串行 WASM 队列线程上执行；net.send 在这里
// 同步等 URLSession 完成（信号量），所以绝不能在主线程调 WASM。

enum AidokuImportID: Int32 {
    case envPrint = 0
    case envAbort
    case stdBufferLen
    case stdReadBuffer
    case stdDestroy
    case defaultsGet
    case netInit
    case netSetURL
    case netSetHeader
    case netSend
    case netDataLen
    case netReadData
    case netHTML
    case htmlSelect
    case htmlSelectFirst
    case htmlSize
    case htmlGet
    case htmlParent
    case htmlAttr
    case htmlText
    case netGetStatusCode
    case netSetBody
    case netGetURL
    case netGetHeader
    case envSleep
    // 二期 P1 新增。只能往末尾加：rawValue 是桥接层 importID，
    // 插队会让已有 import 全部错位。
    case defaultsSet
    // 二期 P2 新增，同样只能往末尾加。
    case envSendPartialResult
    case stdCurrentDate
    case stdParseDate
    case netSetTimeout
    case netSendAll
    case htmlParse
    case htmlParseFragment
    case htmlInnerHTML
    case htmlData
    case htmlHasClass
    case htmlSetText
    // js 是 P4/P5 的范围，P2 只注册错误桩保证 MIWU 能实例化；
    // P4 实做 context_create/context_eval，P5 实做 webview 4 个。
    case jsContextCreate
    case jsContextEval
    case jsWebViewCreate
    case jsWebViewLoad
    case jsWebViewEval
    case jsWebViewGetCookies

    var module: String {
        switch self {
        case .envPrint, .envAbort, .envSleep,
             .envSendPartialResult: return "env"
        case .stdBufferLen, .stdReadBuffer, .stdDestroy,
             .stdCurrentDate, .stdParseDate: return "std"
        case .defaultsGet, .defaultsSet: return "defaults"
        case .netInit, .netSetURL, .netSetHeader, .netSend,
             .netDataLen, .netReadData, .netHTML,
             .netGetStatusCode, .netSetBody, .netGetURL,
             .netGetHeader, .netSetTimeout, .netSendAll: return "net"
        case .htmlSelect, .htmlSelectFirst, .htmlSize, .htmlGet,
             .htmlParent, .htmlAttr, .htmlText,
             .htmlParse, .htmlParseFragment, .htmlInnerHTML,
             .htmlData, .htmlHasClass, .htmlSetText: return "html"
        case .jsContextCreate, .jsContextEval, .jsWebViewCreate,
             .jsWebViewLoad, .jsWebViewEval,
             .jsWebViewGetCookies: return "js"
        }
    }

    var name: String {
        switch self {
        case .envPrint: return "print"
        case .envAbort: return "abort"
        case .stdBufferLen: return "buffer_len"
        case .stdReadBuffer: return "read_buffer"
        case .stdDestroy: return "destroy"
        case .defaultsGet: return "get"
        case .netInit: return "init"
        case .netSetURL: return "set_url"
        case .netSetHeader: return "set_header"
        case .netSend: return "send"
        case .netDataLen: return "data_len"
        case .netReadData: return "read_data"
        case .netHTML: return "html"
        case .htmlSelect: return "select"
        case .htmlSelectFirst: return "select_first"
        case .htmlSize: return "size"
        case .htmlGet: return "get"
        case .htmlParent: return "parent"
        case .htmlAttr: return "attr"
        case .htmlText: return "text"
        case .netGetStatusCode: return "get_status_code"
        case .netSetBody: return "set_body"
        case .netGetURL: return "get_url"
        case .netGetHeader: return "get_header"
        case .envSleep: return "sleep"
        case .defaultsSet: return "set"
        case .envSendPartialResult: return "send_partial_result"
        case .stdCurrentDate: return "current_date"
        case .stdParseDate: return "parse_date"
        case .netSetTimeout: return "set_timeout"
        case .netSendAll: return "send_all"
        case .htmlParse: return "parse"
        case .htmlParseFragment: return "parse_fragment"
        case .htmlInnerHTML: return "html"
        case .htmlData: return "data"
        case .htmlHasClass: return "has_class"
        case .htmlSetText: return "set_text"
        case .jsContextCreate: return "context_create"
        case .jsContextEval: return "context_eval"
        case .jsWebViewCreate: return "webview_create"
        case .jsWebViewLoad: return "webview_load"
        case .jsWebViewEval: return "webview_eval"
        case .jsWebViewGetCookies: return "webview_get_cookies"
        }
    }

    /// Wasm3 签名格式：返回类型(参数类型)，i=i32 F=f64 v=void
    var signature: String {
        switch self {
        case .envPrint: return "v(ii)"
        case .envAbort: return "v()"
        case .stdBufferLen: return "i(i)"
        case .stdReadBuffer: return "i(iii)"
        case .stdDestroy: return "v(i)"
        case .defaultsGet: return "i(ii)"
        case .netInit: return "i(i)"
        case .netSetURL: return "i(iii)"
        case .netSetHeader: return "i(iiiii)"
        case .netSend: return "i(i)"
        case .netDataLen: return "i(i)"
        case .netReadData: return "i(iii)"
        case .netHTML: return "i(i)"
        case .htmlSelect: return "i(iii)"
        case .htmlSelectFirst: return "i(iii)"
        case .htmlSize: return "i(i)"
        case .htmlGet: return "i(ii)"
        case .htmlParent: return "i(i)"
        case .htmlAttr: return "i(iii)"
        case .htmlText: return "i(i)"
        case .netGetStatusCode: return "i(i)"
        case .netSetBody: return "i(iii)"
        case .netGetURL: return "i(i)"
        case .netGetHeader: return "i(iii)"
        case .envSleep: return "v(i)"
        case .defaultsSet: return "i(iiii)"
        case .envSendPartialResult: return "v(i)"
        case .stdCurrentDate: return "F()"
        case .stdParseDate: return "F(iiiiiiii)"
        case .netSetTimeout: return "i(iF)"
        case .netSendAll: return "i(ii)"
        case .htmlParse: return "i(iiii)"
        case .htmlParseFragment: return "i(iiii)"
        case .htmlInnerHTML: return "i(i)"
        case .htmlData: return "i(i)"
        case .htmlHasClass: return "i(iii)"
        case .htmlSetText: return "i(iii)"
        case .jsContextCreate: return "i()"
        case .jsContextEval: return "i(iii)"
        case .jsWebViewCreate: return "i()"
        case .jsWebViewLoad: return "i(ii)"
        case .jsWebViewEval: return "i(iii)"
        case .jsWebViewGetCookies: return "i(i)"
        }
    }

    static var all: [AidokuImportID] {
        var result: [AidokuImportID] = []
        var raw: Int32 = 0
        while let value = AidokuImportID(rawValue: raw) {
            result.append(value)
            raw += 1
        }
        return result
    }
}

/// import 返回值：多数是 i32，std.current_date / parse_date 是 f64。
/// 桥接层把两者都装进 uint64 槽位（f64 用位模式），trap 单独表示。
enum AidokuImportResult: Equatable {
    case int32(Int32)
    case double(Double)
    case trap
}

/// guest 线性内存的安全访问。指针和长度都来自第三方代码，
/// 每一次读写都要查边界，越界按错误码处理而不是崩。
struct GuestMemory {
    let base: UnsafeMutableRawPointer
    let size: Int

    func read(ptr: Int32, length: Int32) -> Data? {
        guard ptr >= 0, length >= 0,
              Int(ptr) + Int(length) <= size else { return nil }
        if length == 0 { return Data() }
        return Data(bytes: base.advanced(by: Int(ptr)), count: Int(length))
    }

    func readString(ptr: Int32, length: Int32) -> String? {
        guard let data = read(ptr: ptr, length: length) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// 读源传来的值缓冲：[len i32 LE][cap i32 LE][postcard 字节]，
    /// len 含 8 字节头（defaults.set 的 valuePtr 就是这个布局）。
    /// 长度异常一律返回 nil，不信任 guest 给的数字。
    func readValueBuffer(ptr: Int32) -> Data? {
        guard let header = read(ptr: ptr, length: 8) else { return nil }
        let length = Int32(bitPattern: UInt32(header[0])
            | UInt32(header[1]) << 8
            | UInt32(header[2]) << 16
            | UInt32(header[3]) << 24)
        guard length >= 8, length <= 1024 * 1024 else { return nil }
        return read(ptr: ptr + 8, length: length - 8)
    }

    @discardableResult
    func write(ptr: Int32, data: Data) -> Bool {
        guard ptr >= 0, Int(ptr) + data.count <= size else { return false }
        if data.isEmpty { return true }
        data.withUnsafeBytes { buffer in
            if let source = buffer.baseAddress {
                base.advanced(by: Int(ptr)).copyMemory(
                    from: source, byteCount: data.count)
            }
        }
        return true
    }
}

/// 一个源的宿主上下文：descriptor 表、独立 session/cookie、独立 defaults。
final class AidokuHostContext {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 "
        + "Mobile/15E148 Safari/604.1"

    let sourceID: String
    let descriptors = DescriptorStore()
    /// 已触发过的 import（只在 WASM 线程访问）：首次触发记面包屑，
    /// 崩溃时能看出 guest 走到了哪一步。
    private var seenImports: Set<Int32> = []
    let session: URLSession
    /// session 的 cookie 罐（回灌 cf_clearance 用，与 config 里
    /// 塞的是同一个实例）。
    let cookieStorage: HTTPCookieStorage
    /// 手动回灌的 cookie（CF/登录），sendOnce 注入 Cookie 头。
    private var manualCookies: [AidokuCookieRecord] = []
    private let manualCookiesLock = NSLock()
    let defaults: AidokuHostDefaults
    /// CF 验证串行化：send_all 并发命中挑战时只弹一次窗，
    /// 其余等 cookie 回灌后直接重试。
    private let challengeLock = NSLock()
    /// 每域名最近一次用户取消验证的时间（冷却防反复弹窗）。
    private var challengeCancelledAt: [String: Date] = [:]
    /// 每域名最近一次验证通过的时间：send_all 并发命中时，
    /// 后到者发现刚通过就不再弹窗、直接带 cookie 重试。
    private var challengeResolvedAt: [String: Date] = [:]
    /// 宿主侧 CF 过验证用的桥（与源自建 webview 共用按源
    /// 隔离的数据存储，cookie 互通）。只在 challengeLock 内
    /// 或 WASM 线程访问。
    private var challengeBridge: AidokuWebViewBridge?
    /// env.send_partial_result 最近一次回送的 postcard 数据（只读拷贝，
    /// 所有权仍归 guest，宿主不调 free_result）。UI 承接是后续阶段，
    /// P2 先捕获留存，避免源调到时无注册而 trap。
    private(set) var lastPartialResult: Data?

    init(sourceID: String, defaults: AidokuHostDefaults? = nil) {
        self.sourceID = sourceID
        let config = URLSessionConfiguration.ephemeral
        // 每源独立 cookie 罐：源之间不能互相读到登录态（当前 MVP
        // 还没有登录，但隔离从第一天就做，二期不用改）。
        let storage = HTTPCookieStorage()
        config.httpCookieStorage = storage
        self.cookieStorage = storage
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.httpAdditionalHeaders = ["User-Agent": Self.userAgent]
        self.session = URLSession(configuration: config)
        self.defaults = defaults ?? AidokuHostDefaults(sourceID: sourceID)
        if case .string(let json)? = self.defaults.value(
            forKey: "host.manualCookies"),
           let data = json.data(using: .utf8),
           let saved = try? JSONDecoder().decode(
               [AidokuCookieRecord].self, from: data) {
            self.manualCookies = saved
        }
    }

    // MARK: 分发

    func dispatch(importID: Int32, args: [UInt64],
                  memory: GuestMemory) -> AidokuImportResult {
        guard let id = AidokuImportID(rawValue: importID) else {
            return .int32(-1)
        }
        if seenImports.insert(importID).inserted {
            AppLog.breadcrumb(.aidoku,
                              "[\(sourceID)] 首次 import \(id.module).\(id.name)")
        }
        switch id {
        case .envAbort:
            AppLog.error(.aidoku, "[\(sourceID)] 源调用了 abort")
            return .trap
        case .stdCurrentDate:
            return .double(Date().timeIntervalSince1970)
        case .stdParseDate:
            return .double(parseDate(args: args, memory: memory))
        default:
            return .int32(dispatchInt32(id: id, args: args,
                                        memory: memory))
        }
    }

    private func dispatchInt32(id: AidokuImportID, args: [UInt64],
                               memory: GuestMemory) -> Int32 {
        func arg(_ index: Int) -> Int32 {
            guard index < args.count else { return 0 }
            return Int32(bitPattern: UInt32(truncatingIfNeeded: args[index]))
        }
        func argDouble(_ index: Int) -> Double {
            guard index < args.count else { return 0 }
            return Double(bitPattern: args[index])
        }
        switch id {
        case .envPrint:
            if let text = memory.readString(ptr: arg(0), length: arg(1)) {
                AppLog.info(.aidoku, "[\(sourceID)] \(text)")
            }
            return 0
        case .envAbort, .stdCurrentDate, .stdParseDate:
            // dispatch 已先行处理，这里只是满足 switch 穷举
            return -1
        case .stdBufferLen:
            guard let data = descriptors.bufferData(arg(0)) else { return -1 }
            return Int32(data.count)
        case .stdReadBuffer:
            guard let data = descriptors.bufferData(arg(0)) else { return -1 }
            guard arg(2) >= 0, Int(arg(2)) <= data.count else { return -2 }
            let slice = data.prefix(Int(arg(2)))
            return memory.write(ptr: arg(1), data: Data(slice)) ? 0 : -3
        case .stdDestroy:
            descriptors.remove(arg(0))
            return 0
        case .defaultsGet:
            guard let key = memory.readString(ptr: arg(0), length: arg(1)),
                  !key.isEmpty
            else { return -1 }
            // 键不存在按规格返回 -2，源据此走自己的默认值分支
            guard let value = defaults.value(forKey: key) else { return -2 }
            return descriptors.put(.buffer(value.postcardData))
        case .defaultsSet:
            guard let key = memory.readString(ptr: arg(0), length: arg(1)),
                  !key.isEmpty
            else { return -1 }
            let kind = arg(2)
            if kind == 6 {
                // Null = 删键，valuePtr 为 0
                defaults.setValue(nil, forKey: key)
                return 0
            }
            guard let postcard = memory.readValueBuffer(ptr: arg(3)),
                  let value = AidokuDefaultsValue.decode(
                    kind: kind, postcard: postcard)
            else { return -3 }
            defaults.setValue(value, forKey: key)
            return 0
        case .netInit:
            let methods = ["GET", "POST", "PUT", "HEAD", "DELETE",
                           "PATCH", "OPTIONS", "CONNECT", "TRACE"]
            let index = Int(arg(0))
            guard methods.indices.contains(index) else { return -3 }
            return descriptors.put(.request(AidokuHostRequest(
                method: methods[index])))
        case .netSetURL:
            guard let request = descriptors.request(arg(0)) else { return -1 }
            guard let url = memory.readString(ptr: arg(1), length: arg(2))
            else { return -2 }
            request.url = url
            return 0
        case .netSetHeader:
            guard let request = descriptors.request(arg(0)) else { return -1 }
            guard let key = memory.readString(ptr: arg(1), length: arg(2)),
                  let value = memory.readString(ptr: arg(3), length: arg(4))
            else { return -2 }
            request.headers[key] = value
            return 0
        case .netSend:
            return netSend(rid: arg(0))
        case .netDataLen:
            guard let request = descriptors.request(arg(0)),
                  let data = request.data else { return -7 }
            return Int32(data.count)
        case .netReadData:
            guard let request = descriptors.request(arg(0)),
                  let data = request.data else { return -7 }
            guard arg(2) >= 0 else { return -6 }
            let slice = data.prefix(Int(arg(2)))
            return memory.write(ptr: arg(1), data: Data(slice)) ? 0 : -11
        case .netHTML:
            guard let request = descriptors.request(arg(0)),
                  let data = request.data else { return -7 }
            let base = request.finalURL ?? request.url ?? ""
            do {
                let document = try SwiftSoup.parse(data, base)
                return descriptors.put(.element(document, baseURL: base))
            } catch {
                AppLog.warn(.aidoku, "[\(sourceID)] HTML 解析失败")
                return -5
            }
        case .netGetStatusCode:
            guard let request = descriptors.request(arg(0)) else { return -1 }
            return Int32(request.statusCode ?? -7)
        case .netSetBody:
            guard let request = descriptors.request(arg(0)) else { return -1 }
            guard let body = memory.read(ptr: arg(1), length: arg(2))
            else { return -2 }
            request.body = body
            return 0
        case .netGetURL:
            guard let request = descriptors.request(arg(0)),
                  let url = request.finalURL ?? request.url else { return -1 }
            return descriptors.put(.buffer(Data(url.utf8)))
        case .netGetHeader:
            guard let request = descriptors.request(arg(0)) else { return -1 }
            guard let key = memory.readString(ptr: arg(1), length: arg(2))
            else { return -2 }
            let value = request.responseHeaders.first {
                $0.key.caseInsensitiveCompare(key) == .orderedSame
            }?.value
            guard let value else { return -5 }
            return descriptors.put(.buffer(Data(value.utf8)))
        case .envSleep:
            // 同步睡眠（秒），封顶 10 秒防源把线程挂死
            let seconds = min(max(arg(0), 0), 10)
            if seconds > 0 { Thread.sleep(forTimeInterval: TimeInterval(seconds)) }
            return 0
        case .htmlSelect:
            return htmlSelect(rid: arg(0), ptr: arg(1), length: arg(2),
                              memory: memory, firstOnly: false)
        case .htmlSelectFirst:
            return htmlSelect(rid: arg(0), ptr: arg(1), length: arg(2),
                              memory: memory, firstOnly: true)
        case .htmlSize:
            switch descriptors.get(arg(0)) {
            case .elementList(let elements, _): return Int32(elements.count)
            case .element: return 1
            default: return -1
            }
        case .htmlGet:
            guard case .elementList(let elements, let base) =
                    descriptors.get(arg(0)),
                  elements.indices.contains(Int(arg(1))) else { return -1 }
            return descriptors.put(.element(
                elements[Int(arg(1))], baseURL: base))
        case .htmlParent:
            guard case .element(let element, let base) =
                    descriptors.get(arg(0)),
                  let parent = element.parent() else { return -5 }
            return descriptors.put(.element(parent, baseURL: base))
        case .htmlAttr:
            guard let key = memory.readString(ptr: arg(1), length: arg(2))
            else { return -2 }
            guard let element = firstElement(rid: arg(0)) else { return -1 }
            // SwiftSoup 的 attr() 缺失时返回空串、且原生支持 abs: 前缀；
            // 用 hasAttr 区分「没有这个属性」(-5) 和「属性值为空」。
            guard element.hasAttr(key) else { return -5 }
            let value = (try? element.attr(key)) ?? ""
            return descriptors.put(.buffer(Data(value.utf8)))
        case .htmlText:
            let text: String?
            switch descriptors.get(arg(0)) {
            case .element(let element, _):
                text = try? element.text()
            case .elementList(let elements, _):
                text = elements.compactMap { try? $0.text() }
                    .joined(separator: " ")
            default:
                return -1
            }
            guard let text, !text.isEmpty else { return -5 }
            return descriptors.put(.buffer(Data(text.utf8)))
        case .envSendPartialResult:
            capturePartialResult(ptr: arg(0), memory: memory)
            return 0
        case .netSetTimeout:
            guard let request = descriptors.request(arg(0)) else { return -1 }
            let seconds = argDouble(1)
            // 非有限/非正数是无效参数（-2）；上限 120 秒防源把
            // WASM 线程长时间挂住，超过按上限钳制而不是报错。
            guard seconds.isFinite, seconds > 0 else { return -2 }
            request.timeout = min(seconds, 120)
            return 0
        case .netSendAll:
            return netSendAll(ptr: arg(0), count: arg(1), memory: memory)
        case .htmlParse:
            return htmlParse(ptr: arg(0), length: arg(1),
                             basePtr: arg(2), baseLength: arg(3),
                             memory: memory, fragment: false)
        case .htmlParseFragment:
            return htmlParse(ptr: arg(0), length: arg(1),
                             basePtr: arg(2), baseLength: arg(3),
                             memory: memory, fragment: true)
        case .htmlInnerHTML:
            guard let element = firstElement(rid: arg(0)) else { return -1 }
            // innerHTML 为空是合法结果，返回空缓冲而不是错误码
            // （与 attr 空值同理；待探针实测确认）。
            let inner = (try? element.html()) ?? ""
            return descriptors.put(.buffer(Data(inner.utf8)))
        case .htmlData:
            guard let element = firstElement(rid: arg(0)) else { return -1 }
            return descriptors.put(.buffer(Data(element.data().utf8)))
        case .htmlHasClass:
            guard let name = memory.readString(ptr: arg(1), length: arg(2))
            else { return -2 }
            guard let element = firstElement(rid: arg(0)) else { return -1 }
            if name.isEmpty { return 0 }
            return element.hasClass(name) ? 1 : 0
        case .htmlSetText:
            guard let text = memory.readString(ptr: arg(1), length: arg(2))
            else { return -2 }
            guard let element = firstElement(rid: arg(0)) else { return -1 }
            do {
                _ = try element.text(text)
                return 0
            } catch {
                return -4
            }
        case .jsContextCreate:
            guard let context = AidokuJSContext() else {
                AppLog.warn(.aidoku,
                            "[\(sourceID)] js.context_create 创建失败")
                return -1
            }
            // descriptor 表满时 put 返回 -1，guest 的 JsContext
            // 不检查 create 结果，后续 eval 会拿到 -2，正好闭环。
            return descriptors.put(.jsContext(context))
        case .jsContextEval:
            return jsContextEval(rid: arg(0), ptr: arg(1),
                                 length: arg(2), memory: memory)
        case .jsWebViewCreate:
            // 桥对象先建，WKWebView 懒到主线程首次 load 时建；
            // 表满 put 返回 -1，guest 不检查，后续 load 拿 -2。
            let bridge = AidokuWebViewBridge(
                sourceID: sourceID, userAgent: Self.userAgent)
            return descriptors.put(.webView(bridge))
        case .jsWebViewLoad:
            return webViewLoad(webViewRID: arg(0), requestRID: arg(1))
        case .jsWebViewEval:
            return webViewEval(rid: arg(0), ptr: arg(1),
                               length: arg(2), memory: memory)
        case .jsWebViewGetCookies:
            return webViewGetCookies(rid: arg(0))
        }
    }

    // MARK: P2 新增 import 的实现

    /// env.send_partial_result：布局同返回值
    /// [len i32 LE][cap i32 LE][postcard]，len 含 8 字节头；
    /// 错误布局 [-1][cap][realLen][消息] 只记日志不留存。
    /// 所有权归 guest：只拷贝，不调 free_result。
    private func capturePartialResult(ptr: Int32, memory: GuestMemory) {
        guard ptr > 0, let header = memory.read(ptr: ptr, length: 8)
        else {
            AppLog.warn(.aidoku,
                        "[\(sourceID)] send_partial_result 指针无效")
            return
        }
        let length = Int32(bitPattern: UInt32(header[0])
            | UInt32(header[1]) << 8
            | UInt32(header[2]) << 16
            | UInt32(header[3]) << 24)
        if length == -1 {
            AppLog.warn(.aidoku,
                        "[\(sourceID)] send_partial_result 回送的是错误布局，已忽略")
            return
        }
        guard length > 8, length <= 16 * 1024 * 1024,
              let data = memory.read(ptr: ptr + 8, length: length - 8)
        else {
            AppLog.warn(.aidoku,
                        "[\(sourceID)] send_partial_result 长度异常（\(length)）")
            return
        }
        lastPartialResult = data
        AppLog.breadcrumb(.aidoku,
                          "[\(sourceID)] send_partial_result 收到 \(data.count) 字节")
    }

    /// std.parse_date：8 个 i32 参数依次是
    /// (字符串, 格式, locale, 时区) 的 (ptr,len)，locale/时区
    /// 空串表示未指定。失败返回 -1（负数哨兵，待探针实测确认
    /// 是 -1 还是 NaN）；成功返回 Unix 秒。
    private func parseDate(args: [UInt64], memory: GuestMemory) -> Double {
        func arg(_ index: Int) -> Int32 {
            guard index < args.count else { return 0 }
            return Int32(bitPattern: UInt32(truncatingIfNeeded: args[index]))
        }
        guard let string = memory.readString(ptr: arg(0), length: arg(1)),
              let format = memory.readString(ptr: arg(2), length: arg(3)),
              let locale = memory.readString(ptr: arg(4), length: arg(5)),
              let timeZone = memory.readString(ptr: arg(6), length: arg(7))
        else { return -1 }
        return AidokuDateParser.parse(
            string: string, format: format,
            locale: locale, timeZone: timeZone) ?? -1
    }

    /// html.parse / parse_fragment：base_url 供 abs: 解析，可为空。
    /// 片段以 body 元素为根（select/text/html 语义与整页一致）；
    /// 解析失败 -5（与 net.html 一致），字符串无效 -2。
    private func htmlParse(ptr: Int32, length: Int32,
                           basePtr: Int32, baseLength: Int32,
                           memory: GuestMemory,
                           fragment: Bool) -> Int32 {
        guard let html = memory.readString(ptr: ptr, length: length),
              let base = memory.readString(ptr: basePtr,
                                           length: baseLength)
        else { return -2 }
        do {
            if fragment {
                let document = try SwiftSoup.parseBodyFragment(html, base)
                let root: Element = document.body() ?? document
                return descriptors.put(.element(root, baseURL: base))
            }
            let document = try SwiftSoup.parse(html, base)
            return descriptors.put(.element(document, baseURL: base))
        } catch {
            AppLog.warn(.aidoku, "[\(sourceID)] HTML 解析失败")
            return -5
        }
    }

    /// net.send_all：guest 内存里是 count 个 i32 rid。
    /// 全部请求并发发出、逐个结果写回各自 rid；任一失败仍等
    /// 其余完成，返回按数组顺序第一个错误码，全成功返回 0
    /// （返回约定待探针实测）。count 上限 64 防滥用。
    private func netSendAll(ptr: Int32, count: Int32,
                            memory: GuestMemory) -> Int32 {
        guard count >= 0, count <= 64 else { return -2 }
        if count == 0 { return 0 }
        guard let raw = memory.read(ptr: ptr, length: count * 4)
        else { return -2 }
        var requests: [AidokuHostRequest] = []
        for index in 0..<Int(count) {
            let offset = index * 4
            let rid = Int32(bitPattern: UInt32(raw[offset])
                | UInt32(raw[offset + 1]) << 8
                | UInt32(raw[offset + 2]) << 16
                | UInt32(raw[offset + 3]) << 24)
            guard let request = descriptors.request(rid) else {
                return -1
            }
            requests.append(request)
        }
        // 请求对象互不共享、session 线程安全，可以并发；
        // descriptor 表只在上面（WASM 线程）读，不进并发区。
        var codes = [Int32](repeating: 0, count: requests.count)
        let lock = NSLock()
        let group = DispatchGroup()
        for (index, request) in requests.enumerated() {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let code = self.performSend(request)
                lock.lock()
                codes[index] = code
                lock.unlock()
                group.leave()
            }
        }
        group.wait()
        return codes.first { $0 != 0 } ?? 0
    }

    /// js.context_eval：同步求值，返回结果字符串描述符
    /// （裸 UTF-8，guest read_string_and_destroy 读走）。
    /// 错误码走 js 族 JsError：脚本越界/非 UTF-8/超限 -3
    /// InvalidString，rid 不存在或不是 JS 上下文 -2
    /// InvalidContext，求值抛异常/结果不可转字符串 -1
    /// MissingResult。校验顺序（先字符串后上下文）与
    /// aidoku-rs test-runner 参考实现一致。
    /// 注意不能用 GuestMemory.readString：它是 lossy 解码，
    /// 无效 UTF-8 会被替换成 U+FFFD 而不是报错。
    private func jsContextEval(rid: Int32, ptr: Int32, length: Int32,
                               memory: GuestMemory) -> Int32 {
        guard length >= 0,
              length <= Int32(AidokuJSContext.maxScriptBytes),
              let data = memory.read(ptr: ptr, length: length),
              let script = String(bytes: data, encoding: .utf8)
        else { return -3 }
        guard let context = descriptors.jsContext(rid) else {
            return -2
        }
        guard let result = context.evaluate(script) else {
            let detail = context.lastExceptionMessage ?? "未知异常"
            AppLog.warn(.aidoku,
                        "[\(sourceID)] js.context_eval 失败：\(detail)")
            return -1
        }
        return descriptors.put(.buffer(Data(result.utf8)))
    }

    /// js.webview_load：guest 规格里 load 本身不阻塞、靠
    /// wait_for_load 同步，但 MIWU 没 import wait，所以这里
    /// 直接阻塞到加载完成/过验证/取消/超时（见 HostWebView）。
    /// 错误码：webview rid 无效 -2 InvalidContext，请求 rid
    /// 无效或 URL 缺失 -5 InvalidRequest，加载失败/用户取消
    /// -1 MissingResult。成功后 cookie 回灌 session。
    private func webViewLoad(webViewRID: Int32,
                             requestRID: Int32) -> Int32 {
        guard let bridge = descriptors.webView(webViewRID) else {
            return -2
        }
        guard let request = descriptors.request(requestRID),
              let urlString = request.url,
              let url = URL(string: urlString),
              url.scheme == "http" || url.scheme == "https"
        else { return -5 }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        // cf_clearance 绑定 UA：WebView 用宿主 UA 过验证，
        // net 请求必须同 UA，源自设的 UA 一律覆盖。
        urlRequest.setValue(
            Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let host = url.host {
            manualCookiesLock.lock()
            let header = AidokuWebViewBridge.cookieHeader(
                manualCookies, forHost: host)
            manualCookiesLock.unlock()
            if let header {
                if let existing = urlRequest.value(
                    forHTTPHeaderField: "Cookie") {
                    urlRequest.setValue(
                        existing + "; " + header,
                        forHTTPHeaderField: "Cookie")
                } else {
                    urlRequest.setValue(
                        header, forHTTPHeaderField: "Cookie")
                }
            }
        }
        guard bridge.loadBlocking(request: urlRequest) else {
            return -1
        }
        AidokuWebViewBridge.syncCookies(
            bridge.cookiesBlocking(), into: cookieStorage)
        return 0
    }

    /// js.webview_eval：校验顺序与 context_eval 一致
    /// （先字符串 -3，后上下文 -2，执行失败 -1）。
    private func webViewEval(rid: Int32, ptr: Int32, length: Int32,
                             memory: GuestMemory) -> Int32 {
        guard length >= 0,
              length <= Int32(AidokuJSContext.maxScriptBytes),
              let data = memory.read(ptr: ptr, length: length),
              let script = String(bytes: data, encoding: .utf8)
        else { return -3 }
        guard let bridge = descriptors.webView(rid) else {
            return -2
        }
        guard let result = bridge.evalBlocking(script: script) else {
            return -1
        }
        return descriptors.put(.buffer(Data(result.utf8)))
    }

    /// js.webview_get_cookies：返回 postcard Vec<Cookie>；
    /// 顺手回灌 session，源取 cookie 的同时 net 层也同步。
    private func webViewGetCookies(rid: Int32) -> Int32 {
        guard let bridge = descriptors.webView(rid) else {
            return -2
        }
        let cookies = bridge.cookiesBlocking()
        syncCookies(cookies)
        return descriptors.put(
            .buffer(AidokuCookieRecord.encodeList(cookies)))
    }

    /// 把外部（web 登录页）拿到的 cookie 回灌进本源 session。
    func syncCookies(_ records: [AidokuCookieRecord]) {
        AppLog.breadcrumb(
            .aidoku,
            "[\(sourceID)] cookie 回灌 \(records.count) 个："
                + records.map { $0.name }.joined(separator: ","))
        AidokuWebViewBridge.syncCookies(records, into: cookieStorage)
        manualCookiesLock.lock()
        for record in records {
            manualCookies.removeAll {
                $0.name == record.name && $0.domain == record.domain
            }
            manualCookies.append(record)
        }
        let snapshot = manualCookies
        manualCookiesLock.unlock()
        if let data = try? JSONEncoder().encode(snapshot),
           let json = String(data: data, encoding: .utf8) {
            defaults.setValue(
                .string(json), forKey: "host.manualCookies")
        }
    }

    private func firstElement(rid: Int32) -> Element? {
        switch descriptors.get(rid) {
        case .element(let element, _): return element
        case .elementList(let elements, _): return elements.first
        default: return nil
        }
    }

    private func htmlSelect(rid: Int32, ptr: Int32, length: Int32,
                            memory: GuestMemory,
                            firstOnly: Bool) -> Int32 {
        guard let query = memory.readString(ptr: ptr, length: length)
        else { return -2 }
        let roots: [Element]
        let base: String
        switch descriptors.get(rid) {
        case .element(let element, let baseURL):
            roots = [element]
            base = baseURL
        case .elementList(let elements, let baseURL):
            roots = elements
            base = baseURL
        default:
            return -1
        }
        do {
            var found: [Element] = []
            for root in roots {
                let matches = try root.select(query)
                for match in matches {
                    found.append(match)
                    if firstOnly { break }
                }
                if firstOnly && !found.isEmpty { break }
            }
            guard let first = found.first else { return -5 }
            if firstOnly {
                return descriptors.put(.element(first, baseURL: base))
            }
            return descriptors.put(.elementList(found, baseURL: base))
        } catch {
            return -4
        }
    }

    // MARK: net.send（同步阻塞，在 WASM 队列线程上等）

    private func netSend(rid: Int32) -> Int32 {
        guard let request = descriptors.request(rid) else { return -1 }
        return performSend(request)
    }

    /// 单个请求的同步发送，带 CF 挑战拦截（P5）：响应是
    /// Cloudflare 验证页时弹 WebView 让用户过验证，cookie
    /// 回灌 session 后原请求重试一次。挑战页意味着请求被
    /// CF 边缘拦下、没到源站，所以含 POST 的重试不会重复
    /// 提交。用户取消则把挑战页原样还给源（冷却期内不再弹）。
    private func performSend(_ request: AidokuHostRequest) -> Int32 {
        let code = sendOnce(request)
        guard code == 0, let data = request.data,
              AidokuCloudflareDetector.isChallenge(
                statusCode: request.statusCode,
                headers: request.responseHeaders, body: data),
              let urlString = request.finalURL ?? request.url,
              let url = URL(string: urlString),
              let host = url.host
        else { return code }
        challengeLock.lock()
        let shouldPresent = AidokuChallengePolicy.shouldPresent(
            isChallenge: true, alreadyRetried: false,
            lastCancelledAt: challengeCancelledAt[host], now: Date())
        var resolved = false
        if let resolvedAt = challengeResolvedAt[host],
           Date().timeIntervalSince(resolvedAt) < 60 {
            resolved = true
        } else if shouldPresent {
            AppLog.breadcrumb(
                .aidoku,
                "[\(sourceID)] net 命中 CF 验证 \(AppLog.redactURL(url))，弹出过验证")
            let bridge = challengeBridge ?? AidokuWebViewBridge(
                sourceID: sourceID, userAgent: Self.userAgent)
            challengeBridge = bridge
            var pageRequest = URLRequest(url: url)
            pageRequest.setValue(Self.userAgent,
                                 forHTTPHeaderField: "User-Agent")
            resolved = bridge.loadBlocking(request: pageRequest,
                                           knownChallenge: true)
            if resolved {
                syncCookies(bridge.cookiesBlocking())
                challengeCancelledAt[host] = nil
                challengeResolvedAt[host] = Date()
            } else {
                challengeCancelledAt[host] = Date()
                AppLog.warn(
                    .aidoku,
                    "[\(sourceID)] CF 验证未完成（取消/超时），挑战页原样返回源")
            }
        }
        let bridge = challengeBridge
        challengeLock.unlock()
        guard resolved else { return code }
        AppLog.breadcrumb(
            .aidoku, "[\(sourceID)] CF 验证通过，重试原请求")
        let retryCode = sendOnce(request)
        if retryCode == 0, let data = request.data,
           AidokuCloudflareDetector.isChallenge(
               statusCode: request.statusCode,
               headers: request.responseHeaders, body: data),
           let bridge {
            // clearance 回灌仍被拦：改在 WebView 内 fetch。
            var headers = request.headers
            headers.removeValue(forKey: "User-Agent")
            headers.removeValue(forKey: "Cookie")
            let bodyText = request.body.flatMap {
                String(data: $0, encoding: .utf8)
            }
            var fetched = bridge.fetchBlocking(
                url: urlString, method: request.method,
                headers: headers, body: bodyText)
            if fetched?.0 == 403, request.method == "GET",
               let pageURL = URL(string: urlString) {
                // fetch 被单独拦（详情页实测 208 字节 403）：
                // 改整页导航加载后取 DOM。
                var pageRequest = URLRequest(url: pageURL)
                pageRequest.setValue(
                    Self.userAgent, forHTTPHeaderField: "User-Agent")
                if bridge.loadBlocking(request: pageRequest),
                   let html = bridge.evalBlocking(
                       script: "document.documentElement.outerHTML"),
                   html.count > 1000 {
                    fetched = (200, html)
                }
            }
            if let (status, text) = fetched {
                AppLog.breadcrumb(
                    .aidoku,
                    "[\(sourceID)] WebView fetch 兜底 "
                        + "\(text.utf8.count) 字节 状态 \(status)")
                request.data = Data(text.utf8)
                request.statusCode = status
                request.finalURL = urlString
                syncCookies(bridge.cookiesBlocking())
                return 0
            }
            AppLog.warn(
                .aidoku, "[\(sourceID)] WebView fetch 兜底失败")
        }
        return retryCode
    }

    /// 单次同步发送（不含 CF 重试）。net.send 在 WASM 线程
    /// 调用，net.send_all 在并发队列调用；只碰传入的请求
    /// 对象与线程安全的 session/AppLog，不碰 descriptor 表。
    private func sendOnce(_ request: AidokuHostRequest) -> Int32 {
        guard let urlString = request.url,
              let url = URL(string: urlString) else { return -9 }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        // set_timeout 设过就用源给的值（已钳制到 120 秒内），
        // 没设沿用 MVP 的 30 秒。
        let timeout = request.timeout ?? 30
        urlRequest.timeoutInterval = timeout
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        // 源没设 Accept 时给浏览器式默认值：URLSession 默认 */*
        // 在部分站点（Cloudflare 后面）更容易吃到拦截页。
        if urlRequest.value(forHTTPHeaderField: "Accept") == nil {
            urlRequest.setValue(
                "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
                forHTTPHeaderField: "Accept")
        }
        // cf_clearance 绑定 UA 且回灌走手动 Cookie 头：
        // 强制宿主 UA + 注入回灌 cookie，并关掉系统 cookie
        // 处理防 URLSession 覆盖手动头。
        urlRequest.setValue(
            Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let host = url.host {
            manualCookiesLock.lock()
            let header = AidokuWebViewBridge.cookieHeader(
                manualCookies, forHost: host)
            manualCookiesLock.unlock()
            if let header {
                urlRequest.httpShouldHandleCookies = false
                if let existing = urlRequest.value(
                    forHTTPHeaderField: "Cookie") {
                    urlRequest.setValue(
                        existing + "; " + header,
                        forHTTPHeaderField: "Cookie")
                } else {
                    urlRequest.setValue(
                        header, forHTTPHeaderField: "Cookie")
                }
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        var resultData: Data?
        var resultResponse: URLResponse?
        var resultError: Error?
        let task = session.dataTask(with: urlRequest) { data, response, error in
            resultData = data
            resultResponse = response
            resultError = error
            semaphore.signal()
        }
        AppLog.breadcrumb(.aidoku,
                          "[\(sourceID)] net.send \(AppLog.redactURL(url))")
        task.resume()
        if semaphore.wait(timeout: .now() + timeout + 5) == .timedOut {
            task.cancel()
            AppLog.warn(.aidoku,
                        "[\(sourceID)] 请求超时 \(AppLog.redactURL(url))")
            return -10
        }
        if let resultError {
            AppLog.warn(.aidoku,
                        "[\(sourceID)] 请求失败 \(AppLog.redactURL(url))：\(resultError.localizedDescription)")
            return -10
        }
        let data = resultData ?? Data()
        // 响应上限 32MB：漫画页 HTML/JSON 远小于这个，挡住异常大响应。
        guard data.count <= 32 * 1024 * 1024 else { return -10 }
        request.data = data
        if let http = resultResponse as? HTTPURLResponse {
            request.statusCode = http.statusCode
            request.finalURL = http.url?.absoluteString ?? urlString
            request.responseHeaders = http.allHeaderFields.reduce(
                into: [String: String]()) { result, pair in
                if let key = pair.key as? String,
                   let value = pair.value as? String {
                    result[key] = value
                }
            }
        } else {
            request.finalURL = urlString
        }
        // 登录等响应下发的 Set-Cookie 手动收进 manualCookies：
        // httpShouldHandleCookies=false 时系统不存，不收登录态就丢。
        if let http = resultResponse as? HTTPURLResponse,
           let fields = http.allHeaderFields as? [String: String] {
            let cookies = HTTPCookie.cookies(
                withResponseHeaderFields: fields, for: url)
            if !cookies.isEmpty {
                syncCookies(cookies.map {
                    AidokuCookieRecord(
                        name: $0.name, value: $0.value,
                        expiresDate: $0.expiresDate.map {
                            Int64($0.timeIntervalSince1970)
                        },
                        domain: $0.domain, path: $0.path,
                        isSecure: $0.isSecure,
                        isHTTPOnly: $0.isHTTPOnly)
                })
            }
        }
        // 诊断：状态码 + 跳转后最终地址 + 小响应预览。
        // 包子阅读页曾拿到 24 字节拦截响应，只看字节数定位不了。
        var detail = "[\(sourceID)] net.send 返回 \(data.count) 字节"
            + " 状态 \(request.statusCode ?? -1)"
        if let final = request.finalURL, final != urlString,
           let finalURL = URL(string: final) {
            detail += " 跳转到 \(AppLog.redactURL(finalURL))"
        }
        if data.count <= 512,
           let preview = String(data: data, encoding: .utf8) {
            let cleaned = preview
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(160)
            detail += " 内容预览：\(cleaned)"
        }
        AppLog.breadcrumb(.aidoku, detail)
        return 0
    }

    /// 宿主自己发的请求（封面、图片下载）也走这个 session，
    /// 共享 cookie 与 UA；async 版，不阻塞。
    func fetchData(_ urlRequest: URLRequest) async throws -> Data {
        var request = urlRequest
        request.setValue(
            Self.userAgent, forHTTPHeaderField: "User-Agent")
        // 图片只带 cf_clearance 过 CF，不带登录 cookie（3.61 带全量
        // cookie 把站方会话弄乱、登录 400）。
        if let host = request.url?.host {
            manualCookiesLock.lock()
            let clearance = manualCookies.filter {
                $0.name == "cf_clearance"
            }
            manualCookiesLock.unlock()
            if let header = AidokuWebViewBridge.cookieHeader(
                clearance, forHost: host) {
                request.httpShouldHandleCookies = false
                request.setValue(header, forHTTPHeaderField: "Cookie")
            }
        }
        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                throw AidokuError.network("HTTP \(http.statusCode)")
            }
            return data
        } catch {
            // 图片被 CF 拦时走已过验证的 WebView fetch 兜底。
            if let url = request.url {
                let bridge = challengeBridge ?? AidokuWebViewBridge(
                    sourceID: sourceID, userAgent: Self.userAgent)
                challengeBridge = bridge
                let fetched = await Task.detached {
                    bridge.fetchDataBlocking(url: url.absoluteString)
                }.value
                if let fetched, !fetched.isEmpty {
                    return fetched
                }
            }
            throw error
        }
    }
}

/// std.parse_date 的纯逻辑（可单测）。
/// 格式是 Swift DateFormatter 格式串。locale 空串用 en_US_POSIX
/// （固定格式解析不随设备语言漂移），时区空串用设备时区；
/// 时区接受 IANA 标识、UTC/GMT、±HH:mm / ±HHmm 偏移。
/// 任一环节对不上返回 nil，调用方转成 -1 哨兵。
enum AidokuDateParser {
    static func parse(string: String, format: String,
                      locale: String, timeZone: String) -> Double? {
        let trimmed = string.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !format.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = format
        formatter.locale = locale.isEmpty
            ? Locale(identifier: "en_US_POSIX")
            : Locale(identifier: locale)
        if timeZone.isEmpty {
            formatter.timeZone = TimeZone.current
        } else if let zone = resolveTimeZone(timeZone) {
            formatter.timeZone = zone
        } else {
            return nil
        }
        formatter.isLenient = false
        guard let date = formatter.date(from: trimmed) else { return nil }
        return date.timeIntervalSince1970
    }

    static func resolveTimeZone(_ value: String) -> TimeZone? {
        let trimmed = value.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if trimmed == "UTC" || trimmed == "GMT" {
            return TimeZone(secondsFromGMT: 0)
        }
        if let zone = TimeZone(identifier: trimmed) {
            return zone
        }
        // ±HH:mm / ±HHmm / ±HH
        var body = trimmed
        var sign = 1
        if body.hasPrefix("+") {
            body.removeFirst()
        } else if body.hasPrefix("-") {
            sign = -1
            body.removeFirst()
        } else {
            return nil
        }
        let parts = body.split(separator: ":")
        let hours: Int?
        let minutes: Int
        if parts.count == 2 {
            hours = Int(parts[0])
            minutes = Int(parts[1]) ?? -1
        } else if body.count == 4 {
            hours = Int(body.prefix(2))
            minutes = Int(body.suffix(2)) ?? -1
        } else if body.count <= 2 {
            hours = Int(body)
            minutes = 0
        } else {
            return nil
        }
        guard let hours, (0...14).contains(hours),
              (0...59).contains(minutes) else { return nil }
        return TimeZone(secondsFromGMT: sign * (hours * 3600 + minutes * 60))
    }
}

/// C 桥接层的 dispatch 回调入口。host 是 AidokuHostContext 的
/// Unmanaged 指针（runner 持有强引用，runtime 存活期间有效）。
func aidokuHostDispatch(host: UnsafeMutableRawPointer?,
                        importID: Int32,
                        args: UnsafePointer<UInt64>?,
                        argc: Int32,
                        mem: UnsafeMutableRawPointer?,
                        memSize: UInt32,
                        outResult: UnsafeMutablePointer<UInt64>?) -> Int32 {
    guard let host, let mem else { return -1 }
    let context = Unmanaged<AidokuHostContext>
        .fromOpaque(host).takeUnretainedValue()
    var argList: [UInt64] = []
    if let args, argc > 0 {
        for index in 0..<Int(argc) {
            argList.append(args[index])
        }
    }
    let memory = GuestMemory(base: mem, size: Int(memSize))
    switch context.dispatch(importID: importID, args: argList,
                            memory: memory) {
    case .trap:
        return Int32.min // 桥接层约定的 trap 信号
    case .int32(let value):
        outResult?.pointee = UInt64(UInt32(bitPattern: value))
        return 0
    case .double(let value):
        outResult?.pointee = value.bitPattern
        return 0
    }
}
