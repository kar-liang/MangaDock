import Foundation
import SwiftSoup

// MARK: - Host imports 实现
//
// 包子漫画用到的 20 个 import，语义与错误码照探针（probe.py）实现，
// 探针已用真实 .aix + 真实站点验证过。注册表是数据驱动的，
// 二期给 MIWU 加 js/login 等 import 时往表里加行 + 加 case 即可。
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

    var module: String {
        switch self {
        case .envPrint, .envAbort, .envSleep: return "env"
        case .stdBufferLen, .stdReadBuffer, .stdDestroy: return "std"
        case .defaultsGet, .defaultsSet: return "defaults"
        case .netInit, .netSetURL, .netSetHeader, .netSend,
             .netDataLen, .netReadData, .netHTML,
             .netGetStatusCode, .netSetBody, .netGetURL,
             .netGetHeader: return "net"
        case .htmlSelect, .htmlSelectFirst, .htmlSize, .htmlGet,
             .htmlParent, .htmlAttr, .htmlText: return "html"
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
        }
    }

    /// Wasm3 签名格式：返回类型(参数类型)，i=i32 v=void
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
    let defaults: AidokuHostDefaults

    init(sourceID: String) {
        self.sourceID = sourceID
        let config = URLSessionConfiguration.ephemeral
        // 每源独立 cookie 罐：源之间不能互相读到登录态（当前 MVP
        // 还没有登录，但隔离从第一天就做，二期不用改）。
        config.httpCookieStorage = HTTPCookieStorage()
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.httpAdditionalHeaders = ["User-Agent": Self.userAgent]
        self.session = URLSession(configuration: config)
        self.defaults = AidokuHostDefaults(sourceID: sourceID)
    }

    // MARK: 分发

    func dispatch(importID: Int32, args: [Int32],
                  memory: GuestMemory) -> Int32 {
        guard let id = AidokuImportID(rawValue: importID) else { return -1 }
        if seenImports.insert(importID).inserted {
            AppLog.breadcrumb(.aidoku,
                              "[\(sourceID)] 首次 import \(id.module).\(id.name)")
        }
        func arg(_ index: Int) -> Int32 {
            index < args.count ? args[index] : 0
        }
        switch id {
        case .envPrint:
            if let text = memory.readString(ptr: arg(0), length: arg(1)) {
                AppLog.info(.aidoku, "[\(sourceID)] \(text)")
            }
            return 0
        case .envAbort:
            AppLog.error(.aidoku, "[\(sourceID)] 源调用了 abort")
            return Int32.min // 桥接层约定的 trap 信号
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
        guard let urlString = request.url,
              let url = URL(string: urlString) else { return -9 }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = 30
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
        if semaphore.wait(timeout: .now() + 35) == .timedOut {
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
        let (data, response) = try await session.data(for: urlRequest)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw AidokuError.network("HTTP \(http.statusCode)")
        }
        return data
    }
}

/// C 桥接层的 dispatch 回调入口。host 是 AidokuHostContext 的
/// Unmanaged 指针（runner 持有强引用，runtime 存活期间有效）。
func aidokuHostDispatch(host: UnsafeMutableRawPointer?,
                        importID: Int32,
                        args: UnsafePointer<Int32>?,
                        argc: Int32,
                        mem: UnsafeMutableRawPointer?,
                        memSize: UInt32) -> Int32 {
    guard let host, let mem else { return -1 }
    let context = Unmanaged<AidokuHostContext>
        .fromOpaque(host).takeUnretainedValue()
    var argList: [Int32] = []
    if let args, argc > 0 {
        for index in 0..<Int(argc) {
            argList.append(args[index])
        }
    }
    let memory = GuestMemory(base: mem, size: Int(memSize))
    return context.dispatch(importID: importID, args: argList,
                            memory: memory)
}
