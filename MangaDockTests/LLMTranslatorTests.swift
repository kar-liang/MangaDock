import XCTest
@testable import MangaDock

/// 大模型返回解析。3.3 修的就是「解析器只认对象、认不了数组」，
/// 这里把当时离线验证过的真实形态全锁住，改 prompt/解析时别再翻车。
final class LLMTranslatorTests: XCTestCase {

    private func parse(_ raw: String) -> [Int: String] {
        LLMTranslator.parseTranslations(raw)
    }

    func testPlainObject() {
        XCTAssertEqual(parse(#"{"0": "你好", "1": "世界"}"#), [0: "你好", 1: "世界"])
    }

    func testArrayShape() {
        // 模型照抄输入的数组形状 —— 3.3 之前必挂的那种
        let raw = #"[{"id": "0", "text": "你好"}, {"id": "1", "text": "世界"}]"#
        XCTAssertEqual(parse(raw), [0: "你好", 1: "世界"])
    }

    func testArrayWithAliasKeys() {
        let raw = #"[{"index": 0, "translation": "你好"}, {"no": "2", "content": "世界"}]"#
        XCTAssertEqual(parse(raw), [0: "你好", 2: "世界"])
    }

    func testNestedTranslationsWrapper() {
        XCTAssertEqual(parse(#"{"translations": {"0": "你好"}}"#), [0: "你好"])
    }

    func testValueNestedObject() {
        XCTAssertEqual(parse(#"{"0": {"text": "你好"}}"#), [0: "你好"])
    }

    func testMarkdownFence() {
        let raw = "```json\n{\"0\": \"你好\"}\n```"
        XCTAssertEqual(parse(raw), [0: "你好"])
    }

    func testProseAroundJSON() {
        let raw = "好的，这是翻译：{\"0\": \"你好\"} 希望对你有帮助"
        XCTAssertEqual(parse(raw), [0: "你好"])
    }

    func testNumericTranslationValue() {
        XCTAssertEqual(parse(#"{"0": 42}"#), [0: "42"])
    }

    func testEmptyObjectFails() {
        XCTAssertTrue(parse("{}").isEmpty)
    }

    func testPlainTextFails() {
        XCTAssertTrue(parse("这不是 JSON").isEmpty)
    }

    func testTruncatedFails() {
        // 被 max_tokens 截断的输出不该被「截花括号」兜底拼成假结果
        XCTAssertTrue(parse(#"{"0": "你好", "1": "世"#).isEmpty)
    }

    func testEndpointCompletion() {
        XCTAssertEqual(
            LLMConfig(baseURL: "https://api.deepseek.com", apiKey: "k", model: "m").endpoint?.absoluteString,
            "https://api.deepseek.com/v1/chat/completions")
        XCTAssertEqual(
            LLMConfig(baseURL: "https://api.deepseek.com/v1", apiKey: "k", model: "m").endpoint?.absoluteString,
            "https://api.deepseek.com/v1/chat/completions")
        XCTAssertEqual(
            LLMConfig(baseURL: "https://example.com/v1/chat/completions", apiKey: "k", model: "m").endpoint?.absoluteString,
            "https://example.com/v1/chat/completions")
    }
}
