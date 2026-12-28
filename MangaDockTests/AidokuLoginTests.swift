import XCTest
@testable import MangaDock

/// 二期 P3：basic 登录的参数编码、结果解码、持久化往返、
/// 登出清除与失败不覆盖。defaults 用独立 suite、秘密用内存
/// 实现，不碰真机数据；源调用用桩闭包，不跑 WASM。
final class AidokuLoginTests: XCTestCase {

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

    private func makeDefaults(
        sourceID: String = "zh.miwumh",
        secrets: FakeSecrets = FakeSecrets()
    ) -> AidokuHostDefaults {
        let suiteName = "test.aidoku.login.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        return AidokuHostDefaults(
            sourceID: sourceID,
            defaults: UserDefaults(suiteName: suiteName),
            secrets: secrets)
    }

    // MARK: 参数编码（postcard String）

    func testEncodeParameterIsPostcardString() throws {
        // varint 长度 + UTF-8，不是裸字符串
        XCTAssertEqual(
            AidokuBasicLoginCodec.encodeParameter("login"),
            Data([0x05]) + Data("login".utf8))
        XCTAssertEqual(
            AidokuBasicLoginCodec.encodeParameter(""),
            Data([0x00]))
        // 中文按 UTF-8 字节数计长
        let encoded = AidokuBasicLoginCodec.encodeParameter("账号")
        XCTAssertEqual(encoded.first, 6)
        var reader = PostcardReader(encoded)
        XCTAssertEqual(try reader.string(), "账号")
    }

    func testEncodeParameterLongStringUsesVarintLength() throws {
        let long = String(repeating: "a", count: 200)
        var reader = PostcardReader(
            AidokuBasicLoginCodec.encodeParameter(long))
        XCTAssertEqual(try reader.string(), long)
        XCTAssertEqual(reader.remaining, 0)
    }

    // MARK: 结果解码（Result<bool>）

    func testDecodeResultBool() throws {
        XCTAssertTrue(try AidokuBasicLoginCodec.decodeResult(Data([1])))
        XCTAssertFalse(try AidokuBasicLoginCodec.decodeResult(Data([0])))
    }

    func testDecodeResultEmptyDataThrows() {
        XCTAssertThrowsError(
            try AidokuBasicLoginCodec.decodeResult(Data()))
    }

    func testUnimplementedClassification() {
        // 导出不存在（trap 带函数名）与错误码 -2 算未实现
        XCTAssertTrue(AidokuBasicLoginCodec.isUnimplemented(
            errorDescription: "图源运行出错：function handle_basic_login not found"))
        XCTAssertTrue(AidokuBasicLoginCodec.isUnimplemented(
            errorDescription: "图源 handle_basic_login 返回错误码 -2"))
        // 源带消息的真实失败不能冒充未实现
        XCTAssertFalse(AidokuBasicLoginCodec.isUnimplemented(
            errorDescription: "密码错误"))
        XCTAssertFalse(AidokuBasicLoginCodec.isUnimplemented(
            errorDescription: "图源 handle_basic_login 返回错误码 -3"))
    }

    // MARK: 持久化往返与登出清除

    func testRecordSuccessPersistsAcrossInstances() {
        let secrets = FakeSecrets()
        let defaults = makeDefaults(secrets: secrets)
        let state = AidokuLoginState(defaults: defaults, key: "login")
        XCTAssertFalse(state.isLoggedIn)
        XCTAssertNil(state.username)

        state.recordSuccess(username: "alice", password: "s3cret")

        // 新实例读同一份存储 = 重启后恢复已登录态
        let restored = AidokuLoginState(defaults: defaults, key: "login")
        XCTAssertTrue(restored.isLoggedIn)
        XCTAssertEqual(restored.username, "alice")
        XCTAssertEqual(defaults.value(forKey: "login"), .bool(true))
        XCTAssertEqual(defaults.value(forKey: "login.username"),
                       .string("alice"))
        // 密码走秘密存储（生产是 Keychain），不进普通 defaults
        XCTAssertEqual(defaults.value(forKey: "login.password"),
                       .string("s3cret"))
        XCTAssertEqual(secrets.allAccounts(),
                       ["aidoku.zh.miwumh.login.password"])
    }

    func testLogoutClearsCredentialsAndFlag() {
        let secrets = FakeSecrets()
        let defaults = makeDefaults(secrets: secrets)
        let state = AidokuLoginState(defaults: defaults, key: "login")
        state.recordSuccess(username: "alice", password: "s3cret")

        state.logout()

        XCTAssertFalse(state.isLoggedIn)
        XCTAssertEqual(defaults.value(forKey: "login"), .bool(false),
                       "标记置 false 而不是删键，requiresFalse 有明确值")
        XCTAssertNil(state.username)
        XCTAssertNil(defaults.value(forKey: "login.password"))
        XCTAssertTrue(secrets.allAccounts().isEmpty,
                      "Keychain 里的密码要一并删掉")
    }

    func testReloginReplacesOldCredentials() {
        let defaults = makeDefaults()
        let state = AidokuLoginState(defaults: defaults, key: "login")
        state.recordSuccess(username: "alice", password: "old-pass")
        state.recordSuccess(username: "bob", password: "new-pass")
        XCTAssertTrue(state.isLoggedIn)
        XCTAssertEqual(state.username, "bob")
        XCTAssertEqual(defaults.value(forKey: "login.password"),
                       .string("new-pass"))
    }

    // MARK: 登录流程编排（桩源）

    func testAttemptSuccessSavesAndTrimsUsername() async throws {
        let defaults = makeDefaults()
        let state = AidokuLoginState(defaults: defaults, key: "login")
        var received: (String, String, String)?
        let succeeded = try await AidokuBasicLoginFlow.attempt(
            state: state, username: "  alice  ", password: "s3cret"
        ) { key, user, pass in
            received = (key, user, pass)
            return true
        }
        XCTAssertTrue(succeeded)
        XCTAssertEqual(received?.0, "login")
        XCTAssertEqual(received?.1, "alice", "账号去空白后传给源")
        XCTAssertEqual(received?.2, "s3cret", "密码原样传，不修剪")
        XCTAssertTrue(state.isLoggedIn)
        XCTAssertEqual(state.username, "alice")
    }

    func testAttemptFalseDoesNotPersistOrOverwrite() async throws {
        let defaults = makeDefaults()
        let state = AidokuLoginState(defaults: defaults, key: "login")
        state.recordSuccess(username: "alice", password: "old-pass")

        // 重新登录失败（源返回 false）：旧凭据不能被错密码覆盖
        let succeeded = try await AidokuBasicLoginFlow.attempt(
            state: state, username: "alice", password: "wrong"
        ) { _, _, _ in false }
        XCTAssertFalse(succeeded)
        XCTAssertTrue(state.isLoggedIn)
        XCTAssertEqual(defaults.value(forKey: "login.password"),
                       .string("old-pass"))
    }

    func testAttemptErrorPassesThroughAndDoesNotPersist() async {
        let defaults = makeDefaults()
        let state = AidokuLoginState(defaults: defaults, key: "login")
        do {
            _ = try await AidokuBasicLoginFlow.attempt(
                state: state, username: "alice", password: "s3cret"
            ) { _, _, _ in
                throw AidokuError.sourceError("账号已被封禁")
            }
            XCTFail("源的错误消息应原样抛出给 UI")
        } catch {
            XCTAssertEqual(error.localizedDescription, "账号已被封禁")
        }
        XCTAssertFalse(state.isLoggedIn)
        XCTAssertNil(state.username)
    }

    func testAttemptRejectsEmptyCredentialsWithoutCallingSource() async {
        let defaults = makeDefaults()
        let state = AidokuLoginState(defaults: defaults, key: "login")
        var called = false
        do {
            _ = try await AidokuBasicLoginFlow.attempt(
                state: state, username: "   ", password: "s3cret"
            ) { _, _, _ in
                called = true
                return true
            }
            XCTFail("空账号应直接报错")
        } catch {
            XCTAssertFalse(called, "空凭据不该调源")
        }
    }

    // MARK: settings.json login 项解析

    func testLoginMethodParsing() {
        let json = Data("""
        [
          {"type": "login", "key": "login", "title": "账号登录",
           "method": "basic"},
          {"type": "login", "key": "webLogin", "title": "网页登录",
           "method": "web", "url": "https://example.com/login"},
          {"type": "login", "key": "legacyLogin", "title": "旧式登录"}
        ]
        """.utf8)
        let items = AidokuSettingItem.parse(json)
        XCTAssertEqual(items.count, 3)
        XCTAssertTrue(items[0].isBasicLogin)
        XCTAssertFalse(items[1].isBasicLogin,
                       "web 登录是 P5，不能冒充 basic 表单")
        XCTAssertTrue(items[2].isBasicLogin,
                      "method 缺省按 basic 处理")
    }
}
