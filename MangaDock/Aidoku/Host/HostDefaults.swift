import Foundation

// MARK: - defaults 存储层（二期 P1）
//
// Aidoku 的 defaults 是源的持久化键值存储：登录态、自定义域名、
// relay 配置都靠它。宿主侧约定（aidoku-rs guest 规格）：
// - defaults.get(key) -> 描述符，内容是 postcard 编码的值；
//   键不存在返回 -2。源按自己预期的类型解码（Bool/Int/Float/
//   String/Vec<String>），所以存的时候必须记住类型，get 时按
//   同类型编码回去，类型错位 = 源解码失败。
// - defaults.set(key, kind, valuePtr)：kind 0 Data（不透明字节）
//   1 Bool 2 Int(i32) 3 Float(f32) 4 String 5 StringArray 6 Null；
//   valuePtr 指向 guest 内存的 [len][cap][postcard] 缓冲，
//   Null 时为 0，表示删键。
//
// 存储：按源隔离的 UserDefaults suite（与 MVP 的
// mangadock.aidoku.<id> 同一个 suite，老的字符串值继续可读）。
// 凭据类键（token/password/cookie 等）改走 Keychain，
// get/set 语义对源透明；普通键不比现状更差。

/// defaults 里一个带类型的值。
enum AidokuDefaultsValue: Equatable {
    case data(Data)
    case bool(Bool)
    case int(Int32)
    case float(Float)
    case string(String)
    case stringArray([String])

    /// set 的 kind 字节。
    var kind: UInt8 {
        switch self {
        case .data: return 0
        case .bool: return 1
        case .int: return 2
        case .float: return 3
        case .string: return 4
        case .stringArray: return 5
        }
    }

    /// postcard 编码（get 返回给源的就是这份字节）。
    var postcardData: Data {
        var writer = PostcardWriter()
        switch self {
        case .data(let data):
            // 不透明数据原样透传：源 set 的是什么 postcard 字节，
            // get 就还什么，不做二次编码。
            return data
        case .bool(let value):
            writer.boolean(value)
        case .int(let value):
            writer.zigzag(Int64(value))
        case .float(let value):
            writer.f32(value)
        case .string(let value):
            writer.string(value)
        case .stringArray(let value):
            writer.stringList(value)
        }
        return writer.data
    }

    /// 按 kind 解码 set 传来的 postcard 字节；解不出来返回 nil。
    static func decode(kind: Int32, postcard: Data) -> AidokuDefaultsValue? {
        var reader = PostcardReader(postcard)
        do {
            switch kind {
            case 0:
                return .data(postcard)
            case 1:
                return .bool(try reader.boolean())
            case 2:
                let value = try reader.zigzag()
                guard let int = Int32(exactly: value) else { return nil }
                return .int(int)
            case 3:
                return .float(try reader.f32())
            case 4:
                return .string(try reader.string())
            case 5:
                return .stringArray(try reader.stringList())
            default:
                return nil
            }
        } catch {
            return nil
        }
    }

    /// 落盘格式：[kind 字节][postcard 字节]，读回时类型不丢。
    var storedData: Data {
        var data = Data([kind])
        data.append(postcardData)
        return data
    }

    static func fromStoredData(_ data: Data) -> AidokuDefaultsValue? {
        guard let kind = data.first else { return nil }
        return decode(kind: Int32(kind), postcard: Data(data.dropFirst()))
    }
}

/// 凭据类键的秘密存储。生产走 Keychain，测试注入内存实现。
protocol AidokuSecretStore {
    func load(account: String) -> String?
    @discardableResult
    func save(_ value: String, account: String) -> Bool
    func allAccounts() -> [String]
}

struct AidokuKeychainSecretStore: AidokuSecretStore {
    func load(account: String) -> String? {
        Keychain.load(account: account)
    }

    @discardableResult
    func save(_ value: String, account: String) -> Bool {
        // Keychain.save 传空串 = 删除该条目
        Keychain.save(value, account: account)
    }

    func allAccounts() -> [String] {
        Keychain.allAccounts()
    }
}

/// 一个源的 defaults。WASM 线程（get/set）与主线程（设置页）
/// 都会访问，内部用锁串行化复合操作。
final class AidokuHostDefaults {
    let sourceID: String
    private let defaults: UserDefaults
    /// suite 创建失败退回 standard 时为 false：removeAll 不能
    /// 把整个 App 的 defaults 清掉。
    private let isDedicatedSuite: Bool
    private let secrets: AidokuSecretStore
    private let lock = NSLock()

    /// 带类型条目在 suite 里的键前缀，和老的字符串条目分开，
    /// 避免把 postcard 字节当字符串读。
    private static let typedPrefix = "md.defaults."

    init(sourceID: String,
         defaults: UserDefaults? = nil,
         secrets: AidokuSecretStore = AidokuKeychainSecretStore()) {
        self.sourceID = sourceID
        if let defaults {
            self.defaults = defaults
            self.isDedicatedSuite = true
        } else if let suite = UserDefaults(
            suiteName: "mangadock.aidoku.\(sourceID)") {
            self.defaults = suite
            self.isDedicatedSuite = true
        } else {
            self.defaults = .standard
            self.isDedicatedSuite = false
        }
        self.secrets = secrets
    }

    /// 凭据类键判定：键名含这些词就进 Keychain。
    /// MIWU 的 relayToken、登录键、cloudflare cookie 键都会命中；
    /// customBaseUrl/relayUrl 这类普通配置不命中。
    static func isSensitiveKey(_ key: String) -> Bool {
        let lowered = key.lowercased()
        let markers = ["token", "password", "passwd", "secret",
                       "cookie", "credential", "auth", "session"]
        return markers.contains { lowered.contains($0) }
    }

    private func secretAccount(for key: String) -> String {
        "aidoku.\(sourceID).\(key)"
    }

    func value(forKey key: String) -> AidokuDefaultsValue? {
        lock.lock()
        defer { lock.unlock() }
        if Self.isSensitiveKey(key),
           let encoded = secrets.load(account: secretAccount(for: key)),
           let data = Data(base64Encoded: encoded),
           let value = AidokuDefaultsValue.fromStoredData(data) {
            return value
        }
        if let data = defaults.data(forKey: Self.typedPrefix + key),
           let value = AidokuDefaultsValue.fromStoredData(data) {
            return value
        }
        // MVP 时代的遗留：字符串直接存在 suite 里（包子在用）。
        if let string = defaults.string(forKey: key) {
            return .string(string)
        }
        return nil
    }

    /// 写一个值；传 nil 表示删键（kind 6 Null）。
    func setValue(_ value: AidokuDefaultsValue?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        let sensitive = Self.isSensitiveKey(key)
        guard let value else {
            defaults.removeObject(forKey: Self.typedPrefix + key)
            defaults.removeObject(forKey: key)
            if sensitive {
                secrets.save("", account: secretAccount(for: key))
            }
            return
        }
        if sensitive {
            secrets.save(value.storedData.base64EncodedString(),
                         account: secretAccount(for: key))
            // 凭据不留在 UserDefaults 里（包括旧版本可能写下的）
            defaults.removeObject(forKey: Self.typedPrefix + key)
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(value.storedData, forKey: Self.typedPrefix + key)
        // 字符串值同步一份裸字符串，兼容 MVP 的旧读法与排查
        if case .string(let string) = value {
            defaults.set(string, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    /// 只在键不存在时写入（settings.json 默认值注入用，
    /// 不能覆盖用户已经改过的值）。
    func setValueIfAbsent(_ value: AidokuDefaultsValue, forKey key: String) {
        if self.value(forKey: key) == nil {
            setValue(value, forKey: key)
        }
    }

    /// 安装/更新源时注入默认值：
    /// - settings.json 声明的 default（类型按设置项类型对齐）
    /// - manifest languages -> "languages" 键（Aidoku 应用惯例，
    ///   有些源没这个键直接不返回结果）
    /// 已存在的键一律不覆盖。
    func injectDefaults(settings: [AidokuSettingItem],
                        languages: [String]?) {
        for item in AidokuSettingItem.flattened(settings) {
            guard let key = item.key,
                  let value = item.defaultDefaultsValue else { continue }
            setValueIfAbsent(value, forKey: key)
        }
        if let languages, !languages.isEmpty {
            setValueIfAbsent(.stringArray(languages), forKey: "languages")
        }
    }

    /// 删除源时清掉它的全部 defaults（含 Keychain 里的凭据）。
    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        if isDedicatedSuite {
            for key in defaults.dictionaryRepresentation().keys {
                defaults.removeObject(forKey: key)
            }
        }
        let prefix = "aidoku.\(sourceID)."
        for account in secrets.allAccounts() where account.hasPrefix(prefix) {
            secrets.save("", account: account)
        }
    }
}
