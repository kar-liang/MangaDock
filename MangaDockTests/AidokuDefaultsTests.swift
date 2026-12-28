import XCTest
@testable import MangaDock

/// 二期 P1：defaults 存储层、settings.json 默认值注入与类型对齐、
/// manifest/settings 解析。defaults 用独立 suite、秘密用内存实现，
/// 不碰真机数据。
final class AidokuDefaultsTests: XCTestCase {

    private final class FakeSecrets: AidokuSecretStore {
        var storage: [String: String] = [:]
        func load(account: String) -> String? { storage[account] }
        @discardableResult
        func save(_ value: String, account: String) -> Bool {
            if value.isEmpty {
                storage.removeValue(forKey: account)
            } else {
                storage[account] = value
            }
            return true
        }
        func allAccounts() -> [String] { Array(storage.keys) }
    }

    private var suiteNames: [String] = []

    override func tearDown() {
        for name in suiteNames {
            UserDefaults(suiteName: name)?
                .removePersistentDomain(forName: name)
        }
        suiteNames = []
        super.tearDown()
    }

    private func makeDefaults(sourceID: String,
                              secrets: FakeSecrets = FakeSecrets())
        -> AidokuHostDefaults {
        let suiteName = "test.aidoku.\(sourceID).\(UUID().uuidString)"
        suiteNames.append(suiteName)
        return AidokuHostDefaults(
            sourceID: sourceID,
            defaults: UserDefaults(suiteName: suiteName),
            secrets: secrets)
    }

    // MARK: kind 全类型往返

    func testAllKindsRoundTripThroughStore() {
        let defaults = makeDefaults(sourceID: "zh.test")
        let cases: [(String, AidokuDefaultsValue)] = [
            ("dataKey", .data(Data([0x01, 0x02, 0xFF]))),
            ("boolKey", .bool(true)),
            ("boolFalseKey", .bool(false)),
            ("intKey", .int(-12345)),
            ("intMaxKey", .int(Int32.max)),
            ("floatKey", .float(2.5)),
            ("stringKey", .string("https://example.com")),
            ("arrayKey", .stringArray(["zh", "en"])),
            ("emptyArrayKey", .stringArray([])),
        ]
        for (key, value) in cases {
            defaults.setValue(value, forKey: key)
            XCTAssertEqual(defaults.value(forKey: key), value,
                           "键 \(key) 往返后类型/值应不变")
        }
        XCTAssertNil(defaults.value(forKey: "missingKey"))
    }

    func testPostcardEncodingMatchesKind() throws {
        // get 返回给源的字节必须能按源预期的类型解码
        var boolReader = PostcardReader(
            AidokuDefaultsValue.bool(true).postcardData)
        XCTAssertTrue(try boolReader.boolean())

        var intReader = PostcardReader(
            AidokuDefaultsValue.int(-7).postcardData)
        XCTAssertEqual(try intReader.zigzag(), -7)

        var floatReader = PostcardReader(
            AidokuDefaultsValue.float(1.25).postcardData)
        XCTAssertEqual(try floatReader.f32(), 1.25)

        var stringReader = PostcardReader(
            AidokuDefaultsValue.string("abc").postcardData)
        XCTAssertEqual(try stringReader.string(), "abc")

        var arrayReader = PostcardReader(
            AidokuDefaultsValue.stringArray(["a", "b"]).postcardData)
        XCTAssertEqual(try arrayReader.stringList(), ["a", "b"])
    }

    func testDecodeRejectsBadKindAndTruncatedData() {
        XCTAssertNil(AidokuDefaultsValue.decode(kind: 99,
                                                postcard: Data([0])))
        XCTAssertNil(AidokuDefaultsValue.decode(kind: 4,
                                                postcard: Data([0x05, 0x61])))
        XCTAssertNil(AidokuDefaultsValue.decode(kind: 2,
                                                postcard: Data()))
    }

    func testNullDeletesKey() {
        let defaults = makeDefaults(sourceID: "zh.test")
        defaults.setValue(.string("x"), forKey: "customBaseUrl")
        XCTAssertNotNil(defaults.value(forKey: "customBaseUrl"))
        defaults.setValue(nil, forKey: "customBaseUrl")
        XCTAssertNil(defaults.value(forKey: "customBaseUrl"))
    }

    func testLegacyPlainStringStillReadable() {
        // MVP 时代字符串直接存在 suite 里，升级后不能读不到
        let suiteName = "test.aidoku.legacy.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let suite = UserDefaults(suiteName: suiteName)
        suite?.set("https://legacy.example.com", forKey: "customBaseUrl")
        let defaults = AidokuHostDefaults(sourceID: "zh.legacy",
                                          defaults: suite,
                                          secrets: FakeSecrets())
        XCTAssertEqual(defaults.value(forKey: "customBaseUrl"),
                       .string("https://legacy.example.com"))
    }

    // MARK: 按源隔离

    func testSourcesAreIsolated() {
        let first = makeDefaults(sourceID: "zh.one")
        let second = makeDefaults(sourceID: "zh.two")
        first.setValue(.string("one"), forKey: "customBaseUrl")
        XCTAssertNil(second.value(forKey: "customBaseUrl"))
        second.setValue(.string("two"), forKey: "customBaseUrl")
        XCTAssertEqual(first.value(forKey: "customBaseUrl"), .string("one"))
        XCTAssertEqual(second.value(forKey: "customBaseUrl"), .string("two"))
    }

    // MARK: 凭据类键走秘密存储

    func testSensitiveKeysGoToSecretStore() {
        let secrets = FakeSecrets()
        let defaults = makeDefaults(sourceID: "zh.miwumh", secrets: secrets)
        defaults.setValue(.string("relay-secret"), forKey: "relayToken")
        defaults.setValue(.string("https://relay.example.com"),
                          forKey: "relayUrl")

        XCTAssertEqual(defaults.value(forKey: "relayToken"),
                       .string("relay-secret"))
        XCTAssertEqual(secrets.allAccounts(),
                       ["aidoku.zh.miwumh.relayToken"],
                       "只有凭据键进秘密存储，普通配置不进")

        defaults.setValue(nil, forKey: "relayToken")
        XCTAssertNil(defaults.value(forKey: "relayToken"))
        XCTAssertTrue(secrets.allAccounts().isEmpty)
    }

    func testSensitiveKeyDetection() {
        XCTAssertTrue(AidokuHostDefaults.isSensitiveKey("relayToken"))
        XCTAssertTrue(AidokuHostDefaults.isSensitiveKey("login.password"))
        XCTAssertTrue(AidokuHostDefaults.isSensitiveKey("cloudflareCookie"))
        XCTAssertFalse(AidokuHostDefaults.isSensitiveKey("customBaseUrl"))
        XCTAssertFalse(AidokuHostDefaults.isSensitiveKey("relayUrl"))
        XCTAssertFalse(AidokuHostDefaults.isSensitiveKey("languages"))
    }

    // MARK: settings.json 解析与默认值注入

    private var sampleSettingsJSON: Data {
        Data("""
        [
          {"type": "group", "title": "站点", "items": [
            {"type": "text", "key": "customBaseUrl", "title": "自定义域名",
             "default": "https://example.com"},
            {"type": "text", "key": "relayUrl", "title": "Relay 地址"},
            {"type": "text", "key": "relayToken", "title": "Relay 令牌"}
          ]},
          {"type": "switch", "key": "useRelay", "title": "使用 Relay",
           "default": true},
          {"type": "segment", "key": "isListView", "title": "列表样式",
           "values": ["网格", "列表"], "default": 1},
          {"type": "select", "key": "quality", "title": "画质",
           "values": ["low", "high"], "titles": ["低", "高"],
           "default": "high"},
          {"type": "multi-select", "key": "tags", "title": "标签",
           "values": ["a", "b"], "default": ["a"]},
          {"type": "stepper", "key": "concurrency", "title": "并发",
           "default": 3, "minimumValue": 1, "maximumValue": 8},
          {"type": "login", "key": "login", "title": "账号登录"},
          {"type": "switch", "key": "relayOnly", "title": "仅 Relay",
           "default": false, "requires": "useRelay"}
        ]
        """.utf8)
    }

    func testSettingsParsingAndDefaultInjection() {
        let items = AidokuSettingItem.parse(sampleSettingsJSON)
        XCTAssertEqual(items.count, 8)

        let defaults = makeDefaults(sourceID: "zh.miwumh")
        defaults.injectDefaults(settings: items, languages: ["zh"])

        // 类型必须与源的解码预期对齐
        XCTAssertEqual(defaults.value(forKey: "customBaseUrl"),
                       .string("https://example.com"))
        XCTAssertEqual(defaults.value(forKey: "useRelay"), .bool(true))
        XCTAssertEqual(defaults.value(forKey: "isListView"), .int(1),
                       "segment 存 Int 下标，不是字符串")
        XCTAssertEqual(defaults.value(forKey: "quality"), .string("high"))
        XCTAssertEqual(defaults.value(forKey: "tags"), .stringArray(["a"]))
        XCTAssertEqual(defaults.value(forKey: "concurrency"), .int(3))
        XCTAssertEqual(defaults.value(forKey: "languages"),
                       .stringArray(["zh"]))
        // 没声明 default 的 text 与 login 不注入
        XCTAssertNil(defaults.value(forKey: "relayUrl"))
        XCTAssertNil(defaults.value(forKey: "relayToken"))
        XCTAssertNil(defaults.value(forKey: "login"))
    }

    func testInjectionDoesNotOverwriteUserValue() {
        let items = AidokuSettingItem.parse(sampleSettingsJSON)
        let defaults = makeDefaults(sourceID: "zh.miwumh")
        defaults.setValue(.string("https://mine.example.com"),
                          forKey: "customBaseUrl")
        defaults.injectDefaults(settings: items, languages: ["zh"])
        XCTAssertEqual(defaults.value(forKey: "customBaseUrl"),
                       .string("https://mine.example.com"),
                       "更新源时注入不能覆盖用户已改的值")
    }

    func testSelectWithoutDefaultInjectsFirstValue() {
        let json = Data("""
        [{"type": "select", "key": "quality", "title": "画质",
          "values": ["low", "high"]}]
        """.utf8)
        let defaults = makeDefaults(sourceID: "zh.test")
        defaults.injectDefaults(settings: AidokuSettingItem.parse(json),
                                languages: nil)
        XCTAssertEqual(defaults.value(forKey: "quality"), .string("low"))
    }

    func testMismatchedDefaultTypeIsNotInjected() {
        // switch 声明了字符串 default：宁可不注入也不能存错类型
        let json = Data("""
        [{"type": "switch", "key": "flag", "title": "开关",
          "default": "yes"}]
        """.utf8)
        let defaults = makeDefaults(sourceID: "zh.test")
        defaults.injectDefaults(settings: AidokuSettingItem.parse(json),
                                languages: nil)
        XCTAssertNil(defaults.value(forKey: "flag"))
    }

    func testRequiresVisibility() {
        let items = AidokuSettingItem.parse(sampleSettingsJSON)
        let defaults = makeDefaults(sourceID: "zh.miwumh")
        defaults.injectDefaults(settings: items, languages: nil)
        let relayOnly = AidokuSettingItem.flattened(items)
            .first(where: { $0.key == "relayOnly" })
        XCTAssertEqual(relayOnly?.isVisible(defaults: defaults), true)
        defaults.setValue(.bool(false), forKey: "useRelay")
        XCTAssertEqual(relayOnly?.isVisible(defaults: defaults), false)
    }

    // MARK: manifest 解析

    func testManifestWithListingsAndConfig() throws {
        let json = Data("""
        {"info": {"id": "zh.miwumh", "name": "MIWU", "version": 3,
                  "urls": ["https://example.com"], "languages": ["zh"],
                  "minAppVersion": "0.9.0"},
         "config": {"allowsBaseUrlSelect": true},
         "listings": [{"name": "最新", "kind": "default"},
                      {"name": "热门"}]}
        """.utf8)
        let manifest = try JSONDecoder().decode(
            AidokuSourceManifest.self, from: json)
        XCTAssertEqual(manifest.info.id, "zh.miwumh")
        XCTAssertEqual(manifest.config?.allowsBaseUrlSelect, true)
        XCTAssertEqual(manifest.listings?.count, 2)
        XCTAssertEqual(manifest.listings?.first?.name, "最新")
    }
}
