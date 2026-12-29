import Foundation
import JavaScriptCore

// MARK: - js.context_create / context_eval（二期 P4）
//
// 独立 JavaScriptCore 上下文，无 DOM、无 WebView（webview 全套是
// P5，CF 路线未定前不碰）。每个 AidokuJSContext 用 JSContext()
// 默认构造，即独立 JSVirtualMachine：上下文之间全局变量互不可见，
// 代价是比共享 VM 重一点，源一般只建一两个，可接受。
//
// 语义依据 aidoku-rs guest 侧 imports/js.rs 与 test-runner 的
// 参考宿主实现（接口规格，非猜测）：
// - context_eval 返回结果字符串描述符，guest 用
//   read_string_and_destroy 读裸 UTF-8 并 destroy；
// - 结果转字符串是 JS 的 ToString：字符串原样、数字/布尔按 JS
//   写法（3、true）、null -> "null"、undefined -> "undefined"、
//   对象 -> "[object Object]"、数组逗号拼接。源想要结构化结果
//   应自己 JSON.stringify，这也是 Aidoku 源的惯例；
// - 错误码走 js 模块自己的 JsError 枚举：-1 MissingResult
//   （求值抛异常/结果转字符串失败）、-2 InvalidContext
//   （rid 不存在或不是 JS 上下文）、-3 InvalidString
//   （脚本指针越界或非 UTF-8）。注意与 html/net 的 -1=无效 rid
//   不同族，别混；
// - 校验顺序与参考实现一致：先字符串（-3）后上下文（-2）。
//
// 线程：JSContext 非线程安全。create/eval/destroy 都发生在源的
// 串行 WASM 队列上（与 descriptor 表同一模型），天然串行化；
// 不要从 UI 线程直接碰这里的对象。
//
// 风险（未解决，标注待评估）：JSC 同步求值没有现成看门狗，
// 死循环/超长计算会一直占住源的串行队列（与 net.send 同步
// 阻塞同类，但 net 有超时、这里没有）。P4 不自创中断机制；
// 若真机出现源脚本卡死，再评估 JSContextGroup 的 watchdog
// 私有 API 或把求值挪到可弃线程。脚本与结果大小有上限防爆内存。

final class AidokuJSContext {
    /// 脚本大小上限：源内嵌的加密/解密库一般几十到几百 KB，
    /// 8 MiB 足够宽裕，超过按 InvalidString 处理。
    static let maxScriptBytes = 8 * 1024 * 1024
    /// 结果字符串上限，超过按 MissingResult 处理。
    static let maxResultBytes = 16 * 1024 * 1024

    private let context: JSContext
    /// 最近一次求值失败的异常描述（日志用）；成功后清空。
    private(set) var lastExceptionMessage: String?

    init?() {
        guard let context = JSContext() else { return nil }
        self.context = context
    }

    /// 同步求值并按 JS ToString 转成字符串。
    /// 抛异常、语法错误、结果无法转字符串或超限都返回 nil，
    /// 调用方转成 -1 MissingResult；异常信息留在
    /// lastExceptionMessage 供日志定位，上下文之后仍可继续用。
    func evaluate(_ script: String) -> String? {
        lastExceptionMessage = nil
        context.exception = nil
        guard let value = context.evaluateScript(script) else {
            captureException()
            return nil
        }
        if context.exception != nil {
            captureException()
            return nil
        }
        guard let string = value.toString() else {
            captureException()
            return nil
        }
        guard string.utf8.count <= Self.maxResultBytes else {
            lastExceptionMessage = "求值结果超过 \(Self.maxResultBytes) 字节上限"
            return nil
        }
        return string
    }

    private func captureException() {
        lastExceptionMessage = context.exception?.toString()
        context.exception = nil
    }
}
