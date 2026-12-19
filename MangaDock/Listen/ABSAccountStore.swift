import Foundation

/// ABS 账号存储：和漫画的 AppStore profile 体系完全分开。
/// 账号列表（地址/用户名/显示名）存 UserDefaults，密码与 token 存钥匙串
/// （account 前缀 "abs."，和漫画凭据不撞）。
@MainActor
final class ABSAccountStore: ObservableObject {
    static let shared = ABSAccountStore()

    struct Account: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var baseURLString: String
        var username: String

        var baseURL: URL? { URL(string: baseURLString) }
        var title: String {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            return baseURL?.host ?? "Audiobookshelf"
        }
    }

    @Published private(set) var accounts: [Account] = []
    @Published private(set) var activeAccountId: String?
    /// 凭据失效熔断中的账号（卡片变橙、停止自动探测）
    @Published private(set) var authFailedIds: Set<String> = []

    private let defaults = UserDefaults.standard
    private let accountsKey = "mangadock.abs.accounts"
    private let activeKey = "mangadock.abs.activeAccount"
    private let deviceIdKey = "mangadock.abs.deviceId"

    private init() {
        if let data = defaults.data(forKey: accountsKey),
           let list = try? JSONDecoder().decode([Account].self, from: data) {
            accounts = list
        }
        activeAccountId = defaults.string(forKey: activeKey)
        if activeAccountId == nil { activeAccountId = accounts.first?.id }
    }

    /// 备份恢复后重读账号列表，并清掉凭据熔断标记
    func reload() {
        if let data = defaults.data(forKey: accountsKey),
           let list = try? JSONDecoder().decode([Account].self, from: data) {
            accounts = list
        } else {
            accounts = []
        }
        activeAccountId = defaults.string(forKey: activeKey)
        if activeAccountId == nil { activeAccountId = accounts.first?.id }
        authFailedIds.removeAll()
    }

    var activeAccount: Account? {
        accounts.first { $0.id == activeAccountId } ?? accounts.first
    }

    var isConfigured: Bool { !accounts.isEmpty }

    /// 固定设备 id：ABS 按「用户+设备」管 session，id 漂移会攒一堆设备记录。
    var deviceId: String {
        if let existing = defaults.string(forKey: deviceIdKey) { return existing }
        let fresh = UUID().uuidString
        defaults.set(fresh, forKey: deviceIdKey)
        return fresh
    }

    // MARK: - 钥匙串

    private func passwordKey(_ id: String) -> String { "abs.\(id).password" }
    private func accessKey(_ id: String) -> String { "abs.\(id).access" }
    private func refreshKey(_ id: String) -> String { "abs.\(id).refresh" }
    private func legacyKey(_ id: String) -> String { "abs.\(id).legacy" }

    private func persist() {
        if let data = try? JSONEncoder().encode(accounts) {
            defaults.set(data, forKey: accountsKey)
        }
        defaults.set(activeAccountId, forKey: activeKey)
    }

    // MARK: - 客户端工厂

    func client(for account: Account) -> ABSClient? {
        guard let base = account.baseURL else { return nil }
        let client = ABSClient(base: base)
        client.accessToken = Keychain.load(account: accessKey(account.id))
        client.refreshToken = Keychain.load(account: refreshKey(account.id))
        client.legacyToken = Keychain.load(account: legacyKey(account.id))
        client.onTokensChanged = { [weak self, weak client] in
            guard let self, let client else { return }
            Task { @MainActor in
                Keychain.save(client.accessToken ?? "", account: self.accessKey(account.id))
                Keychain.save(client.refreshToken ?? "", account: self.refreshKey(account.id))
                Keychain.save(client.legacyToken ?? "", account: self.legacyKey(account.id))
                self.authFailedIds.remove(account.id)
            }
        }
        client.relogin = { [weak self, weak client] in
            guard let self, let client,
                  let password = await self.password(for: account.id) else { return false }
            do {
                _ = try await client.login(username: account.username, password: password)
                return true
            } catch {
                await self.markAuthFailed(account.id)
                return false
            }
        }
        return client
    }

    func activeClient() -> ABSClient? {
        guard let account = activeAccount else { return nil }
        return client(for: account)
    }

    private func password(for id: String) -> String? {
        Keychain.load(account: passwordKey(id))
    }

    func markAuthFailed(_ id: String) {
        authFailedIds.insert(id)
    }

    func clearAuthFailed(_ id: String) {
        authFailedIds.remove(id)
    }

    // MARK: - 增删改

    /// 添加账号：先真登录一次，通了才存。登录失败抛错给 UI 显示。
    func addAccount(name: String, baseURLString: String,
                    username: String, password: String) async throws -> Account {
        guard let base = URL(string: baseURLString) else { throw ABSClient.ABSError.badResponse("") }
        let client = ABSClient(base: base)
        _ = try await client.login(username: username, password: password)

        let account = Account(id: UUID().uuidString, name: name,
                              baseURLString: baseURLString, username: username)
        Keychain.save(password, account: passwordKey(account.id))
        Keychain.save(client.accessToken ?? "", account: accessKey(account.id))
        Keychain.save(client.refreshToken ?? "", account: refreshKey(account.id))
        Keychain.save(client.legacyToken ?? "", account: legacyKey(account.id))
        accounts.append(account)
        if activeAccountId == nil { activeAccountId = account.id }
        persist()
        return account
    }

    /// 编辑账号：重新登录验证新凭据，通了才覆盖。
    func updateAccount(_ account: Account, password: String?) async throws {
        let effectivePassword = password ?? self.password(for: account.id) ?? ""
        guard let base = account.baseURL else { throw ABSClient.ABSError.badResponse("") }
        let client = ABSClient(base: base)
        _ = try await client.login(username: account.username, password: effectivePassword)

        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[index] = account
        }
        Keychain.save(effectivePassword, account: passwordKey(account.id))
        Keychain.save(client.accessToken ?? "", account: accessKey(account.id))
        Keychain.save(client.refreshToken ?? "", account: refreshKey(account.id))
        Keychain.save(client.legacyToken ?? "", account: legacyKey(account.id))
        authFailedIds.remove(account.id)
        persist()
    }

    func removeAccount(_ id: String) {
        accounts.removeAll { $0.id == id }
        Keychain.save("", account: passwordKey(id))
        Keychain.save("", account: accessKey(id))
        Keychain.save("", account: refreshKey(id))
        Keychain.save("", account: legacyKey(id))
        authFailedIds.remove(id)
        if activeAccountId == id { activeAccountId = accounts.first?.id }
        persist()
    }

    func setActive(_ id: String) {
        guard accounts.contains(where: { $0.id == id }) else { return }
        activeAccountId = id
        persist()
    }
}
