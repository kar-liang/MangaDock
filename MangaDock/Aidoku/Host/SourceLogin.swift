import Foundation

// MARK: - basic 登录流（二期 P3）
//
// settings.json 的 login 项（method 缺省或 "basic"）走源导出
// handle_basic_login(key, username, password) -> Result<bool>
// （aidoku-rs BasicLoginHandler，true = 登录成功）。三个参数都是
// postcard String 描述符；失败有两种形态：返回 false（账号密码
// 不对之类），或错误结果布局带消息（callExport 已转成
// AidokuError.sourceError，消息透传 UI）。
//
// 宿主侧持久化（Aidoku 惯例，键以 login 项的 key 为前缀）：
// - "<key>"            Bool 登录态标记。其他设置项的
//                      requires/requiresFalse 就引用这个键，
//                      源也可能读它判断是否已登录。
// - "<key>.username"  String 账号（普通键，存 defaults）。
// - "<key>.password"  String 密码。键名含 password，
//                      HostDefaults 的凭据判定自动送 Keychain，
//                      不落 UserDefaults。
// 源在 handle_basic_login 内部自己 set 的 token/cookie 等键
// 由源负责，宿主不知道键名：登出只能清宿主这三键，清不掉
// 源内部会话键（下次登录会覆盖；彻底清 = 删源，removeAll
// 已覆盖）。这是 P3 的已知边界，不假装全清。
//
// 失效重登：源没有给宿主「登录已失效」的信号，宿主无法自动
// 检测。最小闭环是设置页已登录态常驻「重新登录」入口：
// 成功才原子替换旧凭据，失败保留旧状态并把源的错误消息
// 显示出来，不拿错密码覆盖已存密码。

/// handle_basic_login 的参数编码与结果解码（纯函数，可单测）。
enum AidokuBasicLoginCodec {
    /// 一个 String 参数的 postcard 字节（varint 长度 + UTF-8）。
    /// 与 get_image_request 的 url 参数同规格，不是裸字符串。
    static func encodeParameter(_ value: String) -> Data {
        var writer = PostcardWriter()
        writer.string(value)
        return writer.data
    }

    /// 解码 Result<bool> 的 postcard 字节：单字节 0/1。
    /// 空数据是源返回损坏，明确报错而不是当成登录失败。
    static func decodeResult(_ data: Data) throws -> Bool {
        var reader = PostcardReader(data)
        do {
            return try reader.boolean()
        } catch {
            throw AidokuError.message("图源登录结果数据损坏（缺少 bool）")
        }
    }

    /// 源没实现 handle_basic_login 时的两种报错形态：
    /// 导出不存在（Wasm3 trap，消息里带函数名或 not found），
    /// 或返回错误码 -2（aidoku-rs 的 Unimplemented）。
    /// 其他 trap/错误不冒充未实现，原样透传给用户排查。
    static func isUnimplemented(errorDescription: String) -> Bool {
        let lowered = errorDescription.lowercased()
        return (lowered.contains("handle_basic_login")
                && lowered.contains("not found"))
            || lowered.contains("错误码 -2")
    }
}

/// handle_web_login 的参数编码（P5）：key 是 postcard String，
/// cookies 拆成 keys/values 两个 Vec<String> 描述符
/// （aidoku-rs WebLoginHandler，宏里 zip 成 HashMap）。
/// 键排序后编码，保证同一组 cookie 编码确定（可单测）。
enum AidokuWebLoginCodec {
    static func encodeCookies(
        _ cookies: [String: String]
    ) -> (keys: Data, values: Data) {
        let sortedKeys = cookies.keys.sorted()
        var keysWriter = PostcardWriter()
        keysWriter.stringList(sortedKeys)
        var valuesWriter = PostcardWriter()
        valuesWriter.stringList(sortedKeys.map { cookies[$0] ?? "" })
        return (keysWriter.data, valuesWriter.data)
    }

    static func isUnimplemented(errorDescription: String) -> Bool {
        let lowered = errorDescription.lowercased()
        return (lowered.contains("handle_web_login")
                && lowered.contains("not found"))
            || lowered.contains("错误码 -2")
    }
}

/// 一个 login 设置项的宿主侧登录态，读写都走该源的 defaults。
struct AidokuLoginState {
    let defaults: AidokuHostDefaults
    /// login 项的 key（如 "login"）。
    let key: String

    var usernameKey: String { "\(key).username" }
    /// 含 password 字样，HostDefaults 自动进 Keychain。
    var passwordKey: String { "\(key).password" }

    var isLoggedIn: Bool {
        if case .bool(let value) = defaults.value(forKey: key) {
            return value
        }
        return false
    }

    var username: String? {
        if case .string(let value) = defaults.value(forKey: usernameKey),
           !value.isEmpty {
            return value
        }
        return nil
    }

    /// 登录成功后落盘：先清旧凭据再写新值，避免重登时
    /// 新账号配旧密码的中间态被源读到。
    func recordSuccess(username: String, password: String) {
        defaults.setValue(nil, forKey: usernameKey)
        defaults.setValue(nil, forKey: passwordKey)
        defaults.setValue(.string(username), forKey: usernameKey)
        defaults.setValue(.string(password), forKey: passwordKey)
        defaults.setValue(.bool(true), forKey: key)
    }

    /// web 登录成功落盘：只置登录态标记，cookie 本身在
    /// WebView 数据存储与 session cookie 罐里（按源隔离），
    /// 不进 defaults。
    func recordWebSuccess() {
        defaults.setValue(.bool(true), forKey: key)
    }

    /// 登出：登录态标记置 false（不是删键，requiresFalse 与
    /// 源读 Bool 时都有明确值），账号密码删掉（密码在
    /// Keychain 里一并删）。源内部会话键不在此列，见文件头。
    func logout() {
        defaults.setValue(.bool(false), forKey: key)
        defaults.setValue(nil, forKey: usernameKey)
        defaults.setValue(nil, forKey: passwordKey)
    }
}

/// 登录尝试的编排：调源、成功才落盘、失败/报错不碰已存状态。
/// login 闭包由 SourceRunner 提供，测试注入桩。
enum AidokuBasicLoginFlow {
    /// 返回源给的 bool；源抛错（带消息的失败、未实现、trap）
    /// 原样向上抛，UI 直接展示 localizedDescription。
    @discardableResult
    static func attempt(
        state: AidokuLoginState,
        username: String,
        password: String,
        login: (String, String, String) async throws -> Bool
    ) async throws -> Bool {
        let trimmedUsername = username
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUsername.isEmpty, !password.isEmpty else {
            throw AidokuError.message("账号和密码不能为空")
        }
        let succeeded = try await login(state.key, trimmedUsername, password)
        if succeeded {
            state.recordSuccess(username: trimmedUsername,
                                password: password)
        }
        return succeeded
    }
}
