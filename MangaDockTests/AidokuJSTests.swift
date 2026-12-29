import XCTest
@testable import MangaDock

/// 二期 P4：js.context_create / context_eval（JavaScriptCore）。
/// 直接驱动 AidokuHostContext.dispatch（假 guest 内存），
/// 语义对照 aidoku-rs guest JsError 枚举与 test-runner 参考实现：
/// 结果 JS ToString 转字符串描述符，-1 MissingResult、
/// -2 InvalidContext、-3 InvalidString（先查字符串后查上下文）。
final class AidokuJSTests: XCTestCase {

    /// 假 guest：64KB 线性内存 + 独立 defaults suite 的宿主上下文。
    private final class Harness {
        let context: AidokuHostContext
        let memory: GuestMemory
        private let base: UnsafeMutableRawPointer
        private var cursor = 1024
        private let suiteName: String

        init() {
            suiteName = "test.aidoku.p4.\(UUID().uuidString)"
            let defaults = AidokuHostDefaults(
                sourceID: "zh.test.p4",
                defaults: UserDefaults(suiteName: suiteName))
            context = AidokuHostContext(
                sourceID: "zh.test.p4", defaults: defaults)
            base = UnsafeMutableRawPointer.allocate(
                byteCount: 64 * 1024, alignment: 8)
            base.initializeMemory(as: UInt8.self, repeating: 0,
                                  count: 64 * 1024)
            memory = GuestMemory(base: base, size: 64 * 1024)
        }

        deinit {
            base.deallocate()
            UserDefaults(suiteName: suiteName)?
                .removePersistentDomain(forName: suiteName)
        }

        func string(_ value: String) -> [UInt64] {
            let data = Data(value.utf8)
            let ptr = cursor
            cursor += data.count + 16
            _ = memory.write(ptr: Int32(ptr), data: data)
            return [UInt64(ptr), UInt64(data.count)]
        }

        func callInt(_ id: AidokuImportID, _ args: [UInt64]) -> Int32 {
            guard case .int32(let value) = context.dispatch(
                importID: id.rawValue, args: args, memory: memory)
            else {
                XCTFail("\(id.module).\(id.name) 应返回 i32")
                return Int32.min
            }
            return value
        }

        func createContext() -> Int32 {
            callInt(.jsContextCreate, [])
        }

        /// 求值并把结果描述符读成字符串（不 destroy，计数断言
        /// 由调用方决定）；错误码原样返回在 rid 里。
        func eval(_ rid: Int32, _ script: String) -> Int32 {
            var args: [UInt64] = [UInt64(UInt32(bitPattern: rid))]
            args += string(script)
            return callInt(.jsContextEval, args)
        }

        func evalString(_ rid: Int32, _ script: String) -> String? {
            let result = eval(rid, script)
            guard result > 0,
                  let data = context.descriptors.bufferData(result)
            else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func slot(_ value: Int32) -> UInt64 {
        UInt64(UInt32(bitPattern: value))
    }

    // MARK: 基本求值与结果转字符串

    func testEvalBasicResults() {
        let harness = Harness()
        let rid = harness.createContext()
        XCTAssertGreaterThan(rid, 0)
        XCTAssertEqual(harness.evalString(rid, "'hello'"), "hello")
        XCTAssertEqual(harness.evalString(rid, "1 + 2"), "3")
        XCTAssertEqual(harness.evalString(rid, "1.5 + 1.5"), "3")
        XCTAssertEqual(harness.evalString(rid, "true"), "true")
        XCTAssertEqual(harness.evalString(rid, "null"), "null")
        XCTAssertEqual(harness.evalString(rid, "undefined"),
                       "undefined")
        XCTAssertEqual(harness.evalString(rid, ""), "undefined")
        // 对象走 JS ToString；结构化结果源应自己 JSON.stringify
        XCTAssertEqual(harness.evalString(rid, "({a: 1})"),
                       "[object Object]")
        XCTAssertEqual(
            harness.evalString(rid, "JSON.stringify({a: 1})"),
            "{\"a\":1}")
        XCTAssertEqual(harness.evalString(rid, "[1, 'x', null]"),
                       "1,x,")
    }

    func testEvalStatePersistsWithinContext() {
        let harness = Harness()
        let rid = harness.createContext()
        XCTAssertEqual(
            harness.evalString(rid, "var counter = 41; counter"),
            "41")
        XCTAssertEqual(
            harness.evalString(rid, "counter += 1; counter"), "42")
        XCTAssertEqual(
            harness.evalString(
                rid, "function add(a, b) { return a + b; } add(2, 3)"),
            "5")
    }

    func testContextsAreIsolated() {
        let harness = Harness()
        let first = harness.createContext()
        let second = harness.createContext()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(
            harness.evalString(first, "var secret = 'one'; secret"),
            "one")
        XCTAssertEqual(
            harness.evalString(second, "typeof secret"), "undefined")
        XCTAssertEqual(
            harness.evalString(second, "var secret = 'two'; secret"),
            "two")
        XCTAssertEqual(harness.evalString(first, "secret"), "one")
    }

    // MARK: 异常与错误码

    func testEvalExceptionReturnsMissingResultAndRecovers() {
        let harness = Harness()
        let rid = harness.createContext()
        XCTAssertEqual(
            harness.eval(rid, "throw new Error('boom')"), -1)
        // 语法错误同样是 -1
        XCTAssertEqual(harness.eval(rid, "var = ;"), -1)
        // 异常后上下文仍可用（exception 已清掉）
        XCTAssertEqual(harness.evalString(rid, "6 * 7"), "42")
    }

    func testEvalInvalidContext() {
        let harness = Harness()
        XCTAssertEqual(harness.eval(9999, "1"), -2)
        XCTAssertEqual(harness.eval(0, "1"), -2)
        XCTAssertEqual(harness.eval(-5, "1"), -2)
        // rid 存在但不是 JS 上下文（是字节缓冲）同样 -2
        let buffer = harness.context.descriptors.put(
            .buffer(Data("x".utf8)))
        XCTAssertEqual(harness.eval(buffer, "1"), -2)
    }

    func testEvalInvalidString() {
        let harness = Harness()
        let rid = harness.createContext()
        // 无效 UTF-8 字节：写进 guest 内存后按 (ptr, len) 传
        let ptr: Int32 = 512
        XCTAssertTrue(harness.memory.write(
            ptr: ptr, data: Data([0x27, 0xFF, 0xFE, 0x27])))
        XCTAssertEqual(
            harness.callInt(.jsContextEval,
                            [slot(rid), slot(ptr), slot(4)]),
            -3)
        // 指针/长度越界
        XCTAssertEqual(
            harness.callInt(.jsContextEval,
                            [slot(rid), slot(64 * 1024), slot(8)]),
            -3)
        XCTAssertEqual(
            harness.callInt(.jsContextEval,
                            [slot(rid), slot(0), slot(-1)]),
            -3)
        // 校验顺序与参考实现一致：字符串和 rid 都无效时先报 -3
        XCTAssertEqual(
            harness.callInt(.jsContextEval,
                            [slot(9999), slot(ptr), slot(4)]),
            -3)
    }

    // MARK: destroy 与描述符回收

    func testDestroyContextThenEval() {
        let harness = Harness()
        let rid = harness.createContext()
        XCTAssertEqual(harness.evalString(rid, "'ok'"), "ok")
        _ = harness.callInt(.stdDestroy, [slot(rid)])
        XCTAssertEqual(harness.eval(rid, "1"), -2)
        // 重复 destroy 不崩
        _ = harness.callInt(.stdDestroy, [slot(rid)])
    }

    func testDescriptorLeakAccounting() {
        let harness = Harness()
        let baseline = harness.context.descriptors.count
        let rid = harness.createContext()
        let result = harness.eval(rid, "'payload'")
        XCTAssertGreaterThan(result, 0)
        XCTAssertEqual(harness.context.descriptors.count,
                       baseline + 2)
        // guest 读完结果 destroy、上下文 Drop 时 destroy：
        // 两边都释放后计数回到基线
        _ = harness.callInt(.stdDestroy, [slot(result)])
        _ = harness.callInt(.stdDestroy, [slot(rid)])
        XCTAssertEqual(harness.context.descriptors.count, baseline)
        XCTAssertEqual(
            harness.callInt(.stdBufferLen, [slot(result)]), -1)
    }

    /// guest 读结果的完整协议：buffer_len + read_buffer。
    func testEvalResultReadableViaBufferProtocol() {
        let harness = Harness()
        let rid = harness.createContext()
        let result = harness.eval(rid, "'你好'.length + ''")
        XCTAssertGreaterThan(result, 0)
        let length = harness.callInt(.stdBufferLen, [slot(result)])
        XCTAssertEqual(length, 1)
        let outPtr: Int32 = 2048
        XCTAssertEqual(
            harness.callInt(.stdReadBuffer,
                            [slot(result), slot(outPtr), slot(length)]),
            0)
        let data = harness.memory.read(ptr: outPtr, length: length)
        XCTAssertEqual(data.map { String(decoding: $0, as: UTF8.self) },
                       "2")
    }

    // MARK: webview 已实做（P5，详见 AidokuWebViewTests）

    func testWebViewCreateAndInvalidDescriptors() {
        let harness = Harness()
        let created = harness.callInt(.jsWebViewCreate, [])
        XCTAssertGreaterThan(created, 0)
        XCTAssertEqual(harness.callInt(.jsWebViewLoad, [0, 0]), -2)
        XCTAssertEqual(
            harness.callInt(.jsWebViewGetCookies, [0]), -2)
        _ = harness.callInt(.stdDestroy, [slot(created)])
    }

    // MARK: AidokuJSContext 直测

    func testJSContextDirect() {
        let context = AidokuJSContext()
        XCTAssertNotNil(context)
        XCTAssertEqual(context?.evaluate("'a' + 'b'"), "ab")
        XCTAssertNil(context?.lastExceptionMessage)
        XCTAssertNil(context?.evaluate("throw 'x'"))
        XCTAssertNotNil(context?.lastExceptionMessage)
        XCTAssertEqual(context?.evaluate("1"), "1")
        XCTAssertNil(context?.lastExceptionMessage)
    }
}
