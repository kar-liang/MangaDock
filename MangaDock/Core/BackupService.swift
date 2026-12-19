import Foundation
import CryptoKit

/// 本地备份/恢复（3.36）：把 App 数据打成一个 JSON 文件导出，
/// 换签名重装、换机时选文件恢复。
///
/// 备份范围（Yuan 2026-12-19 定全套方案）：
/// - UserDefaults 里全部 `mangadock.*` 数据：资源库服务器账号、
///   书架/私密书架/最近阅读/已读标记、听书设置与 ABS 账号、
///   翻译/Bangumi/同步配置、界面设置等；
/// - 钥匙串里的密码：服务器密码、ABS 密码与令牌、翻译 API Key。
/// 不备份：下载的章节文件、本地导入的漫画、各类缓存（可再生），
/// 以及下载记录（指向不存在的文件没有意义）。
///
/// 恢复是覆盖式：先把当前数据另存一份「恢复前备份」再覆盖，
/// 覆盖后原地刷新各数据存储，不用重启 App。

// MARK: - Plist 值

/// UserDefaults 值的可编码包装。UserDefaults 只存 plist 类型，
/// 这里逐一对应，Data/Date 原样保留（账号列表等都是 Data 块）。
enum PlistValue: Codable, Equatable {
    case string(String)
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case date(Date)
    case data(Data)
    case array([PlistValue])
    case dict([String: PlistValue])

    init?(_ any: Any) {
        switch any {
        case let value as String:
            self = .string(value)
        case let value as Data:
            self = .data(value)
        case let value as Date:
            self = .date(value)
        case let value as [Any]:
            var items: [PlistValue] = []
            for element in value {
                guard let converted = PlistValue(element) else { return nil }
                items.append(converted)
            }
            self = .array(items)
        case let value as [String: Any]:
            var dict: [String: PlistValue] = [:]
            for (key, element) in value {
                guard let converted = PlistValue(element) else { return nil }
                dict[key] = converted
            }
            self = .dict(dict)
        case let value as NSNumber:
            // plist 里 Bool 和数字都是 NSNumber，靠 CF 类型区分
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                self = .bool(value.boolValue)
            } else if CFNumberIsFloatType(value) {
                self = .double(value.doubleValue)
            } else {
                self = .int(value.int64Value)
            }
        default:
            return nil
        }
    }

    var plistObject: Any {
        switch self {
        case .string(let value): return value
        case .bool(let value): return value
        case .int(let value): return NSNumber(value: value)
        case .double(let value): return NSNumber(value: value)
        case .date(let value): return value
        case .data(let value): return value
        case .array(let items): return items.map(\.plistObject)
        case .dict(let dict): return dict.mapValues(\.plistObject)
        }
    }

    /// 编码用显式标签 {"k": 类型, "v": 值}，避免字典键与标签撞名
    private enum CodingKeys: String, CodingKey {
        case k, v
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .k) {
        case "s": self = .string(try container.decode(String.self, forKey: .v))
        case "b": self = .bool(try container.decode(Bool.self, forKey: .v))
        case "i": self = .int(try container.decode(Int64.self, forKey: .v))
        case "d": self = .double(try container.decode(Double.self, forKey: .v))
        case "t": self = .date(try container.decode(Date.self, forKey: .v))
        case "a": self = .data(try container.decode(Data.self, forKey: .v))
        case "arr": self = .array(try container.decode([PlistValue].self, forKey: .v))
        case "dict": self = .dict(try container.decode([String: PlistValue].self, forKey: .v))
        default: throw BackupError.corrupt
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .string(let value):
            try container.encode("s", forKey: .k)
            try container.encode(value, forKey: .v)
        case .bool(let value):
            try container.encode("b", forKey: .k)
            try container.encode(value, forKey: .v)
        case .int(let value):
            try container.encode("i", forKey: .k)
            try container.encode(value, forKey: .v)
        case .double(let value):
            try container.encode("d", forKey: .k)
            try container.encode(value, forKey: .v)
        case .date(let value):
            try container.encode("t", forKey: .k)
            try container.encode(value, forKey: .v)
        case .data(let value):
            try container.encode("a", forKey: .k)
            try container.encode(value, forKey: .v)
        case .array(let items):
            try container.encode("arr", forKey: .k)
            try container.encode(items, forKey: .v)
        case .dict(let dict):
            try container.encode("dict", forKey: .k)
            try container.encode(dict, forKey: .v)
        }
    }
}

// MARK: - 备份载荷

struct BackupPayload: Codable {
    var formatVersion: Int
    var appVersion: String
    var createdAt: Date
    var defaults: [String: PlistValue]
    /// 钥匙串 account → 值（服务器密码、ABS 密码/令牌、翻译 API Key）
    var secrets: [String: String]
}

/// 备份文件外层：明文或 AES-GCM 加密的载荷 JSON
struct BackupEnvelope: Codable {
    var magic: String
    var formatVersion: Int
    var encrypted: Bool
    var salt: Data?
    var payload: Data
}

struct BackupSummary: Equatable {
    var createdAt: Date
    var appVersion: String
    var serverCount: Int
    var shelfCount: Int
    var privateShelfCount: Int
    var recentCount: Int
    var absAccountCount: Int
    var encrypted: Bool
}

enum BackupError: LocalizedError, Equatable {
    case notABackup
    case unsupportedVersion(Int)
    case wrongPassword
    case corrupt

    var errorDescription: String? {
        switch self {
        case .notABackup: return "这不是 MangaDock 的备份文件"
        case .unsupportedVersion(let version):
            return "备份格式版本 \(version) 比当前 App 新，请先升级 App 再恢复"
        case .wrongPassword: return "备份密码不对"
        case .corrupt: return "备份文件损坏或不完整"
        }
    }
}

// MARK: - 秘密存储接缝（测试可注入内存实现）

protocol BackupSecretStore {
    func secret(for account: String) -> String?
    func setSecret(_ value: String?, for account: String)
    /// 当前存着的全部 account（恢复时删掉备份里没有的残留秘密）
    func allAccounts() -> [String]
}

struct KeychainSecretStore: BackupSecretStore {
    func secret(for account: String) -> String? {
        Keychain.load(account: account)
    }

    func setSecret(_ value: String?, for account: String) {
        Keychain.save(value ?? "", account: account)
    }

    func allAccounts() -> [String] {
        Keychain.allAccounts()
    }
}

// MARK: - 备份服务

enum BackupService {
    static let currentFormatVersion = 1
    static let magic = "MangaDockBackup"

    /// 收集/覆盖时认的键：全部 mangadock.*，外加一个历史拼写
    /// （Bangumi 映射键写的是 mangodock.*，照收）
    static func isBackupKey(_ key: String) -> Bool {
        key.hasPrefix("mangadock.") || key == "mangodock.bangumi.map"
    }

    /// 不进备份的键：下载记录（文件不备份）、检查更新时间、
    /// 诊断会话标记、同步时间戳（恢复时单独处理，见 apply）
    static let excludedKeys: Set<String> = [
        "mangadock.downloads",
        "mangadock.update.lastAutoCheck",
        "mangadock.diagnostics.sessionActive",
        "mangadock.sync.lastSync",
        "mangadock.sync.updatedAt",
    ]

    // MARK: 收集

    static func collect(defaults: UserDefaults = .standard,
                        secrets: BackupSecretStore = KeychainSecretStore(),
                        now: Date = Date()) -> BackupPayload {
        var collected: [String: PlistValue] = [:]
        for (key, value) in defaults.dictionaryRepresentation()
        where isBackupKey(key) && !excludedKeys.contains(key) {
            if let converted = PlistValue(value) {
                collected[key] = converted
            }
        }
        var secretValues: [String: String] = [:]
        for account in secretAccounts(in: collected) {
            if let value = secrets.secret(for: account), !value.isEmpty {
                secretValues[account] = value
            }
        }
        return BackupPayload(
            formatVersion: currentFormatVersion,
            appVersion: AppVersion.short,
            createdAt: now,
            defaults: collected,
            secrets: secretValues)
    }

    /// 从一份 defaults 字典里枚举钥匙串 account：
    /// 服务器账号 id（旧存档 id 为空时挂在类型名下）、ABS 账号的
    /// 四个键、翻译 API Key。解析只读 id 字段，不耦合具体模型。
    static func secretAccounts(in defaults: [String: PlistValue]) -> [String] {
        var accounts: [String] = []
        for kind in ["webdav", "komga"] {
            var ids = jsonIDs(in: defaults["mangadock.accounts.\(kind)"])
            if ids.isEmpty, let single = jsonID(in: defaults["mangadock.profile.\(kind)"]) {
                ids = [single]
            }
            for id in ids {
                accounts.append(id.isEmpty ? kind : id)
            }
            // 旧存档密码可能还挂在类型名下，一并带上（有才收）
            if !accounts.contains(kind) { accounts.append(kind) }
        }
        for id in jsonIDs(in: defaults["mangadock.abs.accounts"]) where !id.isEmpty {
            accounts.append("abs.\(id).password")
            accounts.append("abs.\(id).access")
            accounts.append("abs.\(id).refresh")
            accounts.append("abs.\(id).legacy")
        }
        accounts.append("translate.apiKey")
        return accounts
    }

    private static func jsonIDs(in value: PlistValue?) -> [String] {
        guard case .data(let data) = value,
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return array.compactMap { $0["id"] as? String }
    }

    private static func jsonID(in value: PlistValue?) -> String? {
        guard case .data(let data) = value,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["id"] as? String
    }

    private static func jsonCount(in value: PlistValue?) -> Int {
        guard case .data(let data) = value,
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any]
        else { return 0 }
        return array.count
    }

    // MARK: 摘要

    static func summary(of payload: BackupPayload, encrypted: Bool) -> BackupSummary {
        let serverCount = ["webdav", "komga"].reduce(0) { sum, kind in
            sum + max(jsonCount(in: payload.defaults["mangadock.accounts.\(kind)"]),
                      jsonID(in: payload.defaults["mangadock.profile.\(kind)"]) != nil ? 1 : 0)
        }
        return BackupSummary(
            createdAt: payload.createdAt,
            appVersion: payload.appVersion,
            serverCount: serverCount,
            shelfCount: jsonCount(in: payload.defaults["mangadock.shelf"]),
            privateShelfCount: jsonCount(in: payload.defaults["mangadock.privateShelf"]),
            recentCount: jsonCount(in: payload.defaults["mangadock.recent"]),
            absAccountCount: jsonCount(in: payload.defaults["mangadock.abs.accounts"]),
            encrypted: encrypted)
    }

    // MARK: 编解码（明文 / 加密）

    static func encode(_ payload: BackupPayload, password: String?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(payload)

        let envelope: BackupEnvelope
        if let password, !password.isEmpty {
            let salt = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
            let key = deriveKey(password: password, salt: salt)
            let sealed = try AES.GCM.seal(payloadData, using: key)
            guard let combined = sealed.combined else { throw BackupError.corrupt }
            envelope = BackupEnvelope(
                magic: magic, formatVersion: currentFormatVersion,
                encrypted: true, salt: salt, payload: combined)
        } else {
            envelope = BackupEnvelope(
                magic: magic, formatVersion: currentFormatVersion,
                encrypted: false, salt: nil, payload: payloadData)
        }
        return try encoder.encode(envelope)
    }

    /// 只看外层：是不是备份、是否加密（导入时先问密码再解）
    static func inspect(_ data: Data) throws -> (encrypted: Bool, formatVersion: Int) {
        let envelope = try decodeEnvelope(data)
        return (envelope.encrypted, envelope.formatVersion)
    }

    static func decode(_ data: Data, password: String?) throws -> BackupPayload {
        let envelope = try decodeEnvelope(data)
        let payloadData: Data
        if envelope.encrypted {
            guard let salt = envelope.salt, let password, !password.isEmpty else {
                throw BackupError.wrongPassword
            }
            let key = deriveKey(password: password, salt: salt)
            do {
                let box = try AES.GCM.SealedBox(combined: envelope.payload)
                payloadData = try AES.GCM.open(box, using: key)
            } catch {
                throw BackupError.wrongPassword
            }
        } else {
            payloadData = envelope.payload
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(BackupPayload.self, from: payloadData) else {
            throw BackupError.corrupt
        }
        guard payload.formatVersion <= currentFormatVersion else {
            throw BackupError.unsupportedVersion(payload.formatVersion)
        }
        return payload
    }

    private static func decodeEnvelope(_ data: Data) throws -> BackupEnvelope {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let envelope = try? decoder.decode(BackupEnvelope.self, from: data),
              envelope.magic == magic else {
            throw BackupError.notABackup
        }
        guard envelope.formatVersion <= currentFormatVersion else {
            throw BackupError.unsupportedVersion(envelope.formatVersion)
        }
        return envelope
    }

    private static func deriveKey(password: String, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(password.utf8)),
            salt: salt,
            info: Data("MangaDockBackup.v1".utf8),
            outputByteCount: 32)
    }

    // MARK: 应用（覆盖式恢复）

    static func apply(_ payload: BackupPayload,
                      defaults: UserDefaults = .standard,
                      secrets: BackupSecretStore = KeychainSecretStore(),
                      now: Date = Date()) {
        // 秘密：当前存着、备份里没有的删掉（覆盖语义，不留孤儿密码）；
        // 备份里的逐个写入
        let staleAccounts = Set(secrets.allAccounts())
            .subtracting(payload.secrets.keys)
        for account in staleAccounts {
            secrets.setSecret(nil, for: account)
        }
        for (account, value) in payload.secrets {
            secrets.setSecret(value, for: account)
        }

        // defaults：备份范围内的旧键先清（备份里没有的），再写入备份的
        for key in defaults.dictionaryRepresentation().keys
        where isBackupKey(key) && !excludedKeys.contains(key)
            && payload.defaults[key] == nil {
            defaults.removeObject(forKey: key)
        }
        for (key, value) in payload.defaults where isBackupKey(key) {
            defaults.set(value.plistObject, forKey: key)
        }

        // 同步保护：恢复的数据视为最新，避免下一次自动同步拉取
        // 服务器上的旧载荷把恢复结果盖掉；下次推送会把恢复态推上去
        defaults.set(now, forKey: "mangadock.sync.updatedAt")
        defaults.removeObject(forKey: "mangadock.sync.lastSync")
    }

    // MARK: 本机备份文件

    /// 扫描目录里能认出的备份文件（导出到 App 文档目录的就在这里）。
    /// 文件选择器的类型匹配在个别设备上会让 .json 点不动，
    /// 这条路不依赖选择器，作为恢复的保底入口。
    static func backupFiles(in directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "json" }
            .filter { url in
                guard let data = try? Data(contentsOf: url) else { return false }
                return (try? inspect(data)) != nil
            }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return l > r
            }
    }

    static func documentsDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    // MARK: 恢复前备份

    static func preRestoreDirectory() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("backups", isDirectory: true)
    }

    /// 覆盖前把当前数据另存一份（明文，仅本机），保留最近 3 份
    @discardableResult
    static func savePreRestoreSnapshot(now: Date = Date()) -> URL? {
        let payload = collect(now: now)
        guard let data = try? encode(payload, password: nil) else { return nil }
        let dir = preRestoreDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = DateFormatter.backupStamp.string(from: now)
        let url = dir.appendingPathComponent("恢复前备份-\(stamp).json")
        guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        prunePreRestoreSnapshots(keep: 3)
        return url
    }

    static func latestPreRestoreSnapshot() -> URL? {
        let dir = preRestoreDirectory()
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .max { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return l < r
            }
    }

    private static func prunePreRestoreSnapshots(keep: Int) {
        let dir = preRestoreDirectory()
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let sorted = files
            .filter { $0.pathExtension == "json" }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return l > r
            }
        for file in sorted.dropFirst(keep) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

extension BackupService {
    /// 恢复落盘后原地刷新各数据存储（不用重启 App）。
    /// 播放先停：账号可能已换，旧会话的流与令牌都不可信；
    /// 停后按恢复出的快照重新挂上次会话。
    @MainActor
    static func reloadAllStores(appStore: AppStore) {
        ListenPlayerEngine.shared.stop()
        appStore.reloadFromDefaults()
        ShelfStore.shared.reload()
        ReadStateStore.shared.reload()
        PrivacyStore.shared.reload()
        SeriesUpdateStore.shared.reload()
        WebComicStore.shared.reload()
        LayoutPreference.shared.reload()
        ABSAccountStore.shared.reload()
        ABSStatusStore.shared.resetAll()
        ServerStatusStore.shared.resetAll()
        ListenPlayerEngine.shared.settings.reload()
        ListenPlayerEngine.shared.restoreLastSession()
        NotificationCenter.default.post(name: .backupDidRestore, object: nil)
    }
}

extension DateFormatter {
    static let backupStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
}

extension Notification.Name {
    /// 备份恢复完成：听书首页等视图级缓存据此刷新
    static let backupDidRestore = Notification.Name("mangadock.backupDidRestore")
}
