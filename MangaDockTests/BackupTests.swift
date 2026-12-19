import XCTest
@testable import MangaDock

/// 本地备份/恢复（3.36）：编解码往返、覆盖语义、加密与版本守卫。
/// defaults 用独立 suite、秘密用内存实现，不碰真机数据。
final class BackupTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "backup-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private final class FakeSecrets: BackupSecretStore {
        var values: [String: String] = [:]
        func secret(for account: String) -> String? { values[account] }
        func setSecret(_ value: String?, for account: String) {
            values[account] = value
        }
        func allAccounts() -> [String] { Array(values.keys) }
    }

    private func jsonData(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func seedDefaults() {
        defaults.set("dark", forKey: "mangadock.appearance")
        defaults.set(true, forKey: "mangadock.syncEnabled")
        defaults.set(jsonData([["id": "p1", "displayName": "家里", "urls": "https://a.example.com", "username": "u1"],
                               ["id": "p2", "displayName": "", "urls": "https://b.example.com", "username": "u2"]]),
                     forKey: "mangadock.accounts.webdav")
        defaults.set("p2", forKey: "mangadock.activeAccount.webdav")
        defaults.set(jsonData([["urlString": "https://a.example.com/m1", "name": "漫画一", "isDirectory": true, "size": 0],
                               ["urlString": "https://a.example.com/m2", "name": "漫画二", "isDirectory": true, "size": 0],
                               ["urlString": "https://a.example.com/m3", "name": "漫画三", "isDirectory": false, "size": 12]]),
                     forKey: "mangadock.shelf")
        defaults.set(jsonData([["id": "abs1", "name": "NAS", "address": "https://abs.example.com", "username": "yuan"]]),
                     forKey: "mangadock.abs.accounts")
        defaults.set(jsonData([["urlString": "https://a.example.com/m1", "page": 3]]),
                     forKey: "mangadock.recent")
        defaults.set(["https://a.example.com/m1": 12, "https://a.example.com/m2": 4],
                     forKey: "mangadock.series.seenCounts")
        defaults.set(jsonData([["folderName": "dl1"]]), forKey: "mangadock.downloads")
        defaults.set("keep-me", forKey: "other.app.key")
    }

    // MARK: - PlistValue

    func testPlistValueRoundTrip() throws {
        let value: [String: PlistValue] = [
            "s": .string("文本"),
            "b": .bool(true),
            "i": .int(-42),
            "d": .double(3.5),
            "t": .date(Date(timeIntervalSince1970: 1_700_000_000)),
            "a": .data(Data([0x00, 0xFF, 0x10])),
            "arr": .array([.int(1), .string("二"), .bool(false)]),
            // 键名与类型标签撞名的字典也不能解错
            "dict": .dict(["s": .int(7), "k": .string("v"), "dict": .bool(true)]),
        ]
        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode([String: PlistValue].self, from: data)
        XCTAssertEqual(decoded, value)
    }

    func testPlistValueFromDefaultsObjects() {
        XCTAssertEqual(PlistValue(NSNumber(value: true)), .bool(true))
        XCTAssertEqual(PlistValue(NSNumber(value: 5)), .int(5))
        XCTAssertEqual(PlistValue(NSNumber(value: 2.5)), .double(2.5))
        XCTAssertEqual(PlistValue("x" as NSString), .string("x"))
        XCTAssertNil(PlistValue(URL(string: "https://example.com")!))
    }

    // MARK: - 收集与覆盖

    func testCollectApplyRoundTrip() {
        seedDefaults()
        let secrets = FakeSecrets()
        secrets.values = [
            "p1": "pass-one",
            "p2": "pass-two",
            "abs.abs1.password": "abs-pass",
            "abs.abs1.access": "access-token",
            "translate.apiKey": "sk-test",
        ]
        let payload = BackupService.collect(defaults: defaults, secrets: secrets)

        XCTAssertEqual(payload.secrets["p1"], "pass-one")
        XCTAssertEqual(payload.secrets["abs.abs1.password"], "abs-pass")
        XCTAssertEqual(payload.secrets["translate.apiKey"], "sk-test")
        XCTAssertNil(payload.defaults["mangadock.downloads"], "下载记录不进备份")
        XCTAssertNil(payload.defaults["other.app.key"], "非 mangadock 键不进备份")

        // 模拟重装后的新状态：数据被改、多了残留键与残留秘密
        defaults.set("light", forKey: "mangadock.appearance")
        defaults.set("stale", forKey: "mangadock.staleKey")
        defaults.removeObject(forKey: "mangadock.shelf")
        secrets.values = ["p1": "changed", "ghost": "old-secret"]

        BackupService.apply(payload, defaults: defaults, secrets: secrets,
                            now: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertEqual(defaults.string(forKey: "mangadock.appearance"), "dark")
        XCTAssertNil(defaults.object(forKey: "mangadock.staleKey"), "备份里没有的旧键应清掉")
        XCTAssertNotNil(defaults.data(forKey: "mangadock.shelf"), "书架应恢复")
        XCTAssertEqual(defaults.string(forKey: "other.app.key"), "keep-me",
                       "备份范围外的键不动")
        XCTAssertNotNil(defaults.data(forKey: "mangadock.downloads"),
                        "下载记录不在备份范围，恢复时保留")
        XCTAssertEqual(secrets.values["p1"], "pass-one")
        XCTAssertEqual(secrets.values["p2"], "pass-two")
        XCTAssertNil(secrets.values["ghost"], "备份里没有的旧秘密应删掉")
        XCTAssertEqual(defaults.object(forKey: "mangadock.sync.updatedAt") as? Date,
                       Date(timeIntervalSince1970: 1_800_000_000),
                       "恢复后同步时间戳应置新，防旧载荷覆盖恢复结果")
    }

    func testSecretAccountsEnumeration() {
        seedDefaults()
        let collected = BackupService.collect(defaults: defaults, secrets: FakeSecrets())
        let accounts = BackupService.secretAccounts(in: collected.defaults)
        XCTAssertTrue(accounts.contains("p1"))
        XCTAssertTrue(accounts.contains("p2"))
        XCTAssertTrue(accounts.contains("abs.abs1.password"))
        XCTAssertTrue(accounts.contains("abs.abs1.refresh"))
        XCTAssertTrue(accounts.contains("translate.apiKey"))
    }

    func testSummaryCounts() {
        seedDefaults()
        let payload = BackupService.collect(defaults: defaults, secrets: FakeSecrets())
        let summary = BackupService.summary(of: payload, encrypted: false)
        XCTAssertEqual(summary.serverCount, 2)
        XCTAssertEqual(summary.shelfCount, 3)
        XCTAssertEqual(summary.absAccountCount, 1)
        XCTAssertEqual(summary.recentCount, 1)
    }

    // MARK: - 文件编解码

    func testPlaintextFileRoundTrip() throws {
        seedDefaults()
        let payload = BackupService.collect(defaults: defaults, secrets: FakeSecrets())
        let data = try BackupService.encode(payload, password: nil)
        let info = try BackupService.inspect(data)
        XCTAssertFalse(info.encrypted)
        let decoded = try BackupService.decode(data, password: nil)
        XCTAssertEqual(decoded.defaults, payload.defaults)
        XCTAssertEqual(decoded.secrets, payload.secrets)
    }

    func testEncryptedFileRoundTripAndWrongPassword() throws {
        seedDefaults()
        let payload = BackupService.collect(defaults: defaults, secrets: FakeSecrets())
        let data = try BackupService.encode(payload, password: "correct horse")
        let info = try BackupService.inspect(data)
        XCTAssertTrue(info.encrypted)
        let decoded = try BackupService.decode(data, password: "correct horse")
        XCTAssertEqual(decoded.defaults, payload.defaults)
        XCTAssertThrowsError(try BackupService.decode(data, password: "wrong")) { error in
            XCTAssertEqual(error as? BackupError, .wrongPassword)
        }
        XCTAssertThrowsError(try BackupService.decode(data, password: nil)) { error in
            XCTAssertEqual(error as? BackupError, .wrongPassword)
        }
    }

    func testBackupFilesScanFiltersByMagic() throws {
        seedDefaults()
        let payload = BackupService.collect(defaults: defaults, secrets: FakeSecrets())
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let valid = dir.appendingPathComponent("MangaDock备份-1.json")
        try BackupService.encode(payload, password: nil).write(to: valid)
        let encrypted = dir.appendingPathComponent("MangaDock备份-2.json")
        try BackupService.encode(payload, password: "pw").write(to: encrypted)
        try Data("{}".utf8).write(to: dir.appendingPathComponent("not-a-backup.json"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("note.txt"))

        let found = BackupService.backupFiles(in: dir)
        XCTAssertEqual(Set(found.map(\.lastPathComponent)),
                       ["MangaDock备份-1.json", "MangaDock备份-2.json"])
    }

    func testRejectsNonBackupAndFutureVersion() throws {
        XCTAssertThrowsError(try BackupService.inspect(Data("hello".utf8))) { error in
            XCTAssertEqual(error as? BackupError, .notABackup)
        }
        let future = BackupEnvelope(
            magic: BackupService.magic, formatVersion: 99,
            encrypted: false, salt: nil, payload: Data())
        let data = try JSONEncoder().encode(future)
        XCTAssertThrowsError(try BackupService.inspect(data)) { error in
            XCTAssertEqual(error as? BackupError, .unsupportedVersion(99))
        }
    }
}
