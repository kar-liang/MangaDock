import Foundation
import SwiftSoup

// MARK: - Descriptor 句柄表
//
// Aidoku ABI 里宿主对象（请求、HTML 元素、字节缓冲）不直接传给
// guest，而是给一个正整数句柄（descriptor/rid），guest 拿着句柄
// 回调宿主操作。负数是错误码，0 是成功，所以句柄从 1 起。
//
// 所有访问都发生在源的串行 WASM 队列上，不需要加锁；
// 但 UI 侧取图片请求描述时也会碰，统一走 runner 的队列。

enum AidokuDescriptor {
    /// 字节缓冲：传给 guest 的模型数据、html attr/text 的返回值
    case buffer(Data)
    case request(AidokuHostRequest)
    case element(Element, baseURL: String)
    case elementList([Element], baseURL: String)
    /// js.context_create 的独立 JS 上下文（P4）。进同一张表是
    /// 为了让 guest 的 std.destroy（JsContext 的 Drop）直接释放
    /// 它，不需要另维护一张表和 destroy 钩子。
    case jsContext(AidokuJSContext)
    /// js.webview_create 的 WebView 桥（P5），同理靠 std.destroy
    /// 释放；cookie 数据存储按源隔离，桥销毁不丢 cf_clearance。
    case webView(AidokuWebViewBridge)
}

/// 宿主侧的 HTTP 请求对象。net.init 创建，set_url/set_header 填充，
/// send 后 data/status/finalURL 有值。
final class AidokuHostRequest {
    var method: String
    var url: String?
    var headers: [String: String] = [:]
    var body: Data?
    var data: Data?
    var statusCode: Int?
    var finalURL: String?
    var responseHeaders: [String: String] = [:]
    /// net.set_timeout 设的秒数（已钳制）；nil 用宿主默认 30 秒。
    var timeout: TimeInterval?

    init(method: String) {
        self.method = method
    }
}

final class DescriptorStore {
    /// 句柄数量上限：源忘了 destroy 或恶意刷句柄时不能无限涨。
    static let maxDescriptors = 4096

    private var objects: [Int32: AidokuDescriptor] = [:]
    private var nextID: Int32 = 1

    func put(_ descriptor: AidokuDescriptor) -> Int32 {
        if objects.count >= Self.maxDescriptors {
            AppLog.warn(.aidoku, "图源 descriptor 超过上限，拒绝新句柄")
            return -1
        }
        let id = nextID
        nextID += 1
        if nextID == Int32.max { nextID = 1 }
        objects[id] = descriptor
        return id
    }

    /// 当前句柄数（泄漏检查/测试用）。
    var count: Int { objects.count }

    func get(_ id: Int32) -> AidokuDescriptor? {
        objects[id]
    }

    func remove(_ id: Int32) {
        objects.removeValue(forKey: id)
    }

    func bufferData(_ id: Int32) -> Data? {
        if case .buffer(let data) = objects[id] { return data }
        return nil
    }

    func request(_ id: Int32) -> AidokuHostRequest? {
        if case .request(let request) = objects[id] { return request }
        return nil
    }

    func jsContext(_ id: Int32) -> AidokuJSContext? {
        if case .jsContext(let context) = objects[id] { return context }
        return nil
    }

    func webView(_ id: Int32) -> AidokuWebViewBridge? {
        if case .webView(let bridge) = objects[id] { return bridge }
        return nil
    }
}
