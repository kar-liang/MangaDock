import Foundation

/// ABS 服务器状态探测：与漫画侧 ServerStatusStore 同一套防封标准——
/// 5 分钟节流、连续失败退避、凭据失效（401）熔断变橙不再自动重试。
/// 探测 = /status 连通 + /api/me 验凭据，成功请求不计封锁。
@MainActor
final class ABSStatusStore: ObservableObject {
    static let shared = ABSStatusStore()

    enum Status: Equatable {
        case unknown
        case online
        case offline
        case authFailed
    }

    @Published private(set) var statuses: [String: Status] = [:]
    @Published private(set) var probing: Set<String> = []

    private var lastProbeAt: [String: Date] = [:]
    private var failureCounts: [String: Int] = [:]

    private init() {}

    func status(for id: String) -> Status {
        statuses[id] ?? .unknown
    }

    func markOnline(_ id: String) {
        statuses[id] = .online
        failureCounts[id] = 0
        lastProbeAt[id] = Date()
    }

    func forget(_ id: String) {
        statuses.removeValue(forKey: id)
        probing.remove(id)
        lastProbeAt.removeValue(forKey: id)
        failureCounts.removeValue(forKey: id)
    }

    func resetAfterEdit(_ id: String) {
        statuses[id] = .unknown
        failureCounts[id] = 0
        lastProbeAt.removeValue(forKey: id)
    }

    /// 备份恢复后全部状态作废，下次进资源库重新探测
    func resetAll() {
        statuses = [:]
        probing = []
        lastProbeAt = [:]
        failureCounts = [:]
    }

    func probe(accounts: [ABSAccountStore.Account], force: Bool) async {
        for account in accounts {
            await probe(account, force: force)
        }
    }

    func probe(_ account: ABSAccountStore.Account, force: Bool) async {
        let id = account.id
        guard !probing.contains(id) else { return }
        if !force {
            if statuses[id] == .authFailed { return }
            let interval = ServerStatusStore.probeInterval(failureStreak: failureCounts[id] ?? 0)
            if let last = lastProbeAt[id], Date().timeIntervalSince(last) < interval {
                return
            }
        }
        guard let base = account.baseURL,
              let client = ABSAccountStore.shared.client(for: account) else { return }
        probing.insert(id)
        defer { probing.remove(id) }

        do {
            _ = try await ABSClient.checkServer(base: base)
            try await client.verifyCredentials()
            guard !Task.isCancelled else { return }
            statuses[id] = .online
            failureCounts[id] = 0
            lastProbeAt[id] = Date()
            ABSAccountStore.shared.clearAuthFailed(id)
        } catch {
            guard !Task.isCancelled else { return }
            lastProbeAt[id] = Date()
            if let absError = error as? ABSClient.ABSError, absError == .authFailed {
                statuses[id] = .authFailed
                ABSAccountStore.shared.markAuthFailed(id)
            } else {
                statuses[id] = .offline
                failureCounts[id] = (failureCounts[id] ?? 0) + 1
            }
        }
    }
}
