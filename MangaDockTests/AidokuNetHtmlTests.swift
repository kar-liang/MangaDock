import XCTest
@testable import MangaDock

/// 二期 P2：net/html 补齐 + parse_date + MIWU 40 个 import 注册表。
/// 直接驱动 AidokuHostContext.dispatch（假 guest 内存），不发真网络：
/// send_all 用无 URL 请求验证批量与错误码路径。
final class AidokuNetHtmlTests: XCTestCase {

    /// 假 guest：64KB 线性内存 + 独立 defaults suite 的宿主上下文。
    private final class Harness {
        let context: AidokuHostContext
        let memory: GuestMemory
        private let base: UnsafeMutableRawPointer
        private var cursor = 1024
        private let suiteName: String

        init() {
            suiteName = "test.aidoku.p2.\(UUID().uuidString)"
            let defaults = AidokuHostDefaults(
                sourceID: "zh.test.p2",
                defaults: UserDefaults(suiteName: suiteName))
            context = AidokuHostContext(
                sourceID: "zh.test.p2", defaults: defaults)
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

        /// 把字符串写进 guest 内存，返回 (ptr, len) 两个槽位。
        func string(_ value: String) -> [UInt64] {
            let data = Data(value.utf8)
            let ptr = cursor
            cursor += data.count + 16
            _ = memory.write(ptr: Int32(ptr), data: data)
            return [UInt64(ptr), UInt64(data.count)]
        }

        func call(_ id: AidokuImportID,
                  _ args: [UInt64]) -> AidokuImportResult {
            context.dispatch(importID: id.rawValue, args: args,
                             memory: memory)
        }

        func callInt(_ id: AidokuImportID, _ args: [UInt64]) -> Int32 {
            guard case .int32(let value) = call(id, args) else {
                XCTFail("\(id.module).\(id.name) 应返回 i32")
                return Int32.min
            }
            return value
        }

        func bufferString(_ rid: Int32) -> String? {
            guard let data = context.descriptors.bufferData(rid)
            else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func slot(_ value: Int32) -> UInt64 {
        UInt64(UInt32(bitPattern: value))
    }

    // MARK: 注册表覆盖 MIWU 40 个 import

    func testRegistryCoversAllMiwuImports() {
        let registered = Set(AidokuImportID.all.map {
            "\($0.module).\($0.name)"
        })
        let miwu: Set<String> = [
            "std.destroy", "std.buffer_len", "std.read_buffer",
            "std.current_date", "std.parse_date",
            "env.print", "env.sleep", "env.abort",
            "env.send_partial_result",
            "net.init", "net.set_url", "net.set_header",
            "net.set_body", "net.set_timeout", "net.send",
            "net.send_all", "net.get_status_code", "net.data_len",
            "net.read_data", "net.html",
            "html.parse", "html.parse_fragment", "html.select",
            "html.select_first", "html.size", "html.get",
            "html.attr", "html.text", "html.html", "html.data",
            "html.has_class", "html.set_text",
            "defaults.get", "defaults.set",
            "js.context_create", "js.context_eval",
            "js.webview_create", "js.webview_load",
            "js.webview_eval", "js.webview_get_cookies",
        ]
        XCTAssertEqual(miwu.count, 40)
        XCTAssertTrue(miwu.isSubset(of: registered),
                      "缺注册：\(miwu.subtracting(registered))")
        // f64 签名：Wasm3 里 F=f64，写错会 link 失败
        XCTAssertEqual(AidokuImportID.stdCurrentDate.signature, "F()")
        XCTAssertEqual(AidokuImportID.stdParseDate.signature,
                       "F(iiiiiiii)")
        XCTAssertEqual(AidokuImportID.netSetTimeout.signature, "i(iF)")
        // rawValue 只能往末尾加，已有编号不许漂移
        XCTAssertEqual(AidokuImportID.envPrint.rawValue, 0)
        XCTAssertEqual(AidokuImportID.defaultsSet.rawValue, 25)
    }

    func testWebViewImportsValidateDescriptors() {
        // P5 已实做 webview 4 个（见 AidokuWebViewTests）：
        // 无效 rid 走 JsError 错误码，不再是统一 -1 桩。
        let harness = Harness()
        let created = harness.callInt(.jsWebViewCreate, [])
        XCTAssertGreaterThan(created, 0)
        // webview rid 无效 -> -2 InvalidContext
        XCTAssertEqual(
            harness.callInt(.jsWebViewLoad, [0, 0]), -2)
        XCTAssertEqual(
            harness.callInt(.jsWebViewGetCookies, [0]), -2)
        // eval 先查字符串（空脚本合法）再查上下文 -> -2
        XCTAssertEqual(
            harness.callInt(.jsWebViewEval, [0, 0, 0]), -2)
        // 请求 rid 无效 -> -5 InvalidRequest
        XCTAssertEqual(
            harness.callInt(
                .jsWebViewLoad, [slot(created), 0]), -5)
        _ = harness.callInt(.stdDestroy, [slot(created)])
    }

    // MARK: std.current_date / parse_date

    func testCurrentDate() {
        let harness = Harness()
        guard case .double(let value) =
                harness.call(.stdCurrentDate, []) else {
            return XCTFail("current_date 应返回 f64")
        }
        XCTAssertEqual(value, Date().timeIntervalSince1970,
                       accuracy: 5)
    }

    func testParseDateNormalAndTimeZones() {
        // 2026-01-02 03:04:05 UTC
        XCTAssertEqual(
            AidokuDateParser.parse(
                string: "2026-01-02 03:04:05",
                format: "yyyy-MM-dd HH:mm:ss",
                locale: "", timeZone: "UTC"),
            1_767_323_045)
        // 偏移写法与 IANA 标识等价
        let shanghai = AidokuDateParser.parse(
            string: "2026-01-02 11:04:05",
            format: "yyyy-MM-dd HH:mm:ss",
            locale: "en_US_POSIX", timeZone: "Asia/Shanghai")
        let offset = AidokuDateParser.parse(
            string: "2026-01-02 11:04:05",
            format: "yyyy-MM-dd HH:mm:ss",
            locale: "", timeZone: "+08:00")
        XCTAssertEqual(shanghai, 1_767_323_045)
        XCTAssertEqual(offset, shanghai)
        // 空 locale/tz：能解析（tz 用设备时区，只验非 nil）
        XCTAssertNotNil(AidokuDateParser.parse(
            string: "2026-01-02", format: "yyyy-MM-dd",
            locale: "", timeZone: ""))
    }

    func testParseDateFailures() {
        XCTAssertNil(AidokuDateParser.parse(
            string: "不是日期", format: "yyyy-MM-dd",
            locale: "", timeZone: "UTC"))
        XCTAssertNil(AidokuDateParser.parse(
            string: "", format: "yyyy-MM-dd",
            locale: "", timeZone: "UTC"))
        XCTAssertNil(AidokuDateParser.parse(
            string: "2026-01-02", format: "",
            locale: "", timeZone: "UTC"))
        XCTAssertNil(AidokuDateParser.parse(
            string: "2026-01-02", format: "yyyy-MM-dd",
            locale: "", timeZone: "不存在/时区"))
        XCTAssertNil(AidokuDateParser.parse(
            string: "2026-01-02", format: "yyyy-MM-dd",
            locale: "", timeZone: "+99:00"))
    }

    func testParseDateThroughDispatch() {
        let harness = Harness()
        var args: [UInt64] = []
        args += harness.string("2026-01-02 03:04:05")
        args += harness.string("yyyy-MM-dd HH:mm:ss")
        args += harness.string("")
        args += harness.string("UTC")
        XCTAssertEqual(harness.call(.stdParseDate, args),
                       .double(1_767_323_045))

        var bad: [UInt64] = []
        bad += harness.string("garbage")
        bad += harness.string("yyyy-MM-dd")
        bad += harness.string("")
        bad += harness.string("")
        XCTAssertEqual(harness.call(.stdParseDate, bad), .double(-1))
    }

    // MARK: net.set_timeout / send_all

    func testSetTimeout() {
        let harness = Harness()
        let rid = harness.callInt(.netInit, [0])
        XCTAssertGreaterThan(rid, 0)

        XCTAssertEqual(
            harness.callInt(.netSetTimeout,
                            [slot(rid), Double(12.5).bitPattern]), 0)
        XCTAssertEqual(
            harness.context.descriptors.request(rid)?.timeout, 12.5)

        // 超上限钳制到 120，不报错
        XCTAssertEqual(
            harness.callInt(.netSetTimeout,
                            [slot(rid), Double(9999).bitPattern]), 0)
        XCTAssertEqual(
            harness.context.descriptors.request(rid)?.timeout, 120)

        // 无效值与无效 rid
        XCTAssertEqual(
            harness.callInt(.netSetTimeout,
                            [slot(rid), Double(0).bitPattern]), -2)
        XCTAssertEqual(
            harness.callInt(.netSetTimeout,
                            [slot(rid), Double.nan.bitPattern]), -2)
        XCTAssertEqual(
            harness.callInt(.netSetTimeout,
                            [slot(9999), Double(5).bitPattern]), -1)
    }

    func testSendAllBatchAndErrors() {
        let harness = Harness()
        // count=0 直接成功；count 超上限/负数是无效参数
        XCTAssertEqual(harness.callInt(.netSendAll, [0, 0]), 0)
        XCTAssertEqual(harness.callInt(.netSendAll, [0, 65]), -2)
        XCTAssertEqual(
            harness.callInt(.netSendAll, [0, slot(-1)]), -2)

        // 两个没设 URL 的请求：批量都尝试，返回第一个错误码 -9，
        // 不发真网络
        let first = harness.callInt(.netInit, [0])
        let second = harness.callInt(.netInit, [0])
        var raw = Data()
        for rid in [first, second] {
            var value = UInt32(bitPattern: rid).littleEndian
            withUnsafeBytes(of: &value) { raw.append(contentsOf: $0) }
        }
        let arrayPtr: Int32 = 512
        XCTAssertTrue(harness.memory.write(ptr: arrayPtr, data: raw))
        XCTAssertEqual(
            harness.callInt(.netSendAll,
                            [slot(arrayPtr), 2]), -9)

        // 数组里混入无效 rid：整批拒绝（-1），不发任何请求
        var badRaw = Data()
        for rid in [first, Int32(9999)] {
            var value = UInt32(bitPattern: rid).littleEndian
            withUnsafeBytes(of: &value) { badRaw.append(contentsOf: $0) }
        }
        XCTAssertTrue(harness.memory.write(ptr: arrayPtr, data: badRaw))
        XCTAssertEqual(
            harness.callInt(.netSendAll,
                            [slot(arrayPtr), 2]), -1)
    }

    // MARK: html 补齐

    func testHTMLParseAndAccessors() {
        let harness = Harness()
        let html = """
        <html><body>
        <div class="card hot"><a href="a.html">标题一</a>
        <script>var x = 1;</script></div>
        <div class="card"><a href="b.html">标题二</a></div>
        </body></html>
        """
        var parseArgs: [UInt64] = []
        parseArgs += harness.string(html)
        parseArgs += harness.string("https://example.com/dir/")
        let doc = harness.callInt(.htmlParse, parseArgs)
        XCTAssertGreaterThan(doc, 0)

        // select + size + get
        var selectArgs: [UInt64] = [slot(doc)]
        selectArgs += harness.string(".card")
        let list = harness.callInt(.htmlSelect, selectArgs)
        XCTAssertGreaterThan(list, 0)
        XCTAssertEqual(harness.callInt(.htmlSize, [slot(list)]), 2)
        let second = harness.callInt(.htmlGet, [slot(list), 1])
        XCTAssertGreaterThan(second, 0)

        // select_first + has_class
        var firstArgs: [UInt64] = [slot(doc)]
        firstArgs += harness.string(".card")
        let first = harness.callInt(.htmlSelectFirst, firstArgs)
        XCTAssertGreaterThan(first, 0)
        var classArgs: [UInt64] = [slot(first)]
        classArgs += harness.string("hot")
        XCTAssertEqual(harness.callInt(.htmlHasClass, classArgs), 1)
        var missingClassArgs: [UInt64] = [slot(first)]
        missingClassArgs += harness.string("cold")
        XCTAssertEqual(
            harness.callInt(.htmlHasClass, missingClassArgs), 0)

        // attr abs: 解析走 base_url
        var linkArgs: [UInt64] = [slot(first)]
        linkArgs += harness.string("a")
        let link = harness.callInt(.htmlSelectFirst, linkArgs)
        var attrArgs: [UInt64] = [slot(link)]
        attrArgs += harness.string("abs:href")
        let href = harness.callInt(.htmlAttr, attrArgs)
        XCTAssertEqual(harness.bufferString(href),
                       "https://example.com/dir/a.html")

        // html（innerHTML）与 data（script 内容）
        let inner = harness.callInt(.htmlInnerHTML, [slot(first)])
        XCTAssertTrue(
            harness.bufferString(inner)?.contains("标题一") ?? false)
        var scriptArgs: [UInt64] = [slot(first)]
        scriptArgs += harness.string("script")
        let script = harness.callInt(.htmlSelectFirst, scriptArgs)
        let data = harness.callInt(.htmlData, [slot(script)])
        XCTAssertEqual(harness.bufferString(data), "var x = 1;")

        // set_text 后 text 读回新值
        var setArgs: [UInt64] = [slot(link)]
        setArgs += harness.string("改过的标题")
        XCTAssertEqual(harness.callInt(.htmlSetText, setArgs), 0)
        let text = harness.callInt(.htmlText, [slot(link)])
        XCTAssertEqual(harness.bufferString(text), "改过的标题")

        // 无匹配沿用包子已验证约定：-5
        var noneArgs: [UInt64] = [slot(doc)]
        noneArgs += harness.string(".不存在")
        XCTAssertEqual(
            harness.callInt(.htmlSelectFirst, noneArgs), -5)
        XCTAssertEqual(harness.callInt(.htmlSelect, noneArgs), -5)
    }

    func testHTMLParseFragment() {
        let harness = Harness()
        var args: [UInt64] = []
        args += harness.string("<p class=\"x\">片段</p><p>二段</p>")
        args += harness.string("")
        let root = harness.callInt(.htmlParseFragment, args)
        XCTAssertGreaterThan(root, 0)
        var selectArgs: [UInt64] = [slot(root)]
        selectArgs += harness.string("p")
        let list = harness.callInt(.htmlSelect, selectArgs)
        XCTAssertEqual(harness.callInt(.htmlSize, [slot(list)]), 2)
        let text = harness.callInt(.htmlText, [slot(root)])
        XCTAssertTrue(
            harness.bufferString(text)?.contains("片段") ?? false)
    }

    func testDescriptorRelease() {
        let harness = Harness()
        var args: [UInt64] = []
        args += harness.string("<p>hi</p>")
        args += harness.string("")
        let doc = harness.callInt(.htmlParse, args)
        XCTAssertGreaterThan(doc, 0)
        let before = harness.context.descriptors.count
        XCTAssertGreaterThan(before, 0)
        _ = harness.call(.stdDestroy, [slot(doc)])
        XCTAssertEqual(harness.context.descriptors.count, before - 1)
        // 重复释放与释放不存在的句柄不能崩
        _ = harness.call(.stdDestroy, [slot(doc)])
        _ = harness.call(.stdDestroy, [slot(9999)])
        XCTAssertEqual(harness.context.descriptors.count, before - 1)
        // 已释放的句柄再用返回错误码
        XCTAssertEqual(harness.callInt(.htmlSize, [slot(doc)]), -1)
    }

    // MARK: env.send_partial_result

    func testSendPartialResultCapture() {
        let harness = Harness()
        // [len=8+3][cap][postcard 3 字节]
        var raw = Data()
        var length = UInt32(11).littleEndian
        var capacity = UInt32(11).littleEndian
        withUnsafeBytes(of: &length) { raw.append(contentsOf: $0) }
        withUnsafeBytes(of: &capacity) { raw.append(contentsOf: $0) }
        raw.append(contentsOf: [0x01, 0x02, 0x03])
        let ptr: Int32 = 256
        XCTAssertTrue(harness.memory.write(ptr: ptr, data: raw))
        _ = harness.call(.envSendPartialResult, [slot(ptr)])
        XCTAssertEqual(harness.context.lastPartialResult,
                       Data([0x01, 0x02, 0x03]))

        // 错误布局不覆盖已捕获数据
        var errorRaw = Data()
        var minusOne = UInt32(bitPattern: -1).littleEndian
        withUnsafeBytes(of: &minusOne) { errorRaw.append(contentsOf: $0) }
        errorRaw.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertTrue(harness.memory.write(ptr: ptr, data: errorRaw))
        _ = harness.call(.envSendPartialResult, [slot(ptr)])
        XCTAssertEqual(harness.context.lastPartialResult,
                       Data([0x01, 0x02, 0x03]))
    }
}
