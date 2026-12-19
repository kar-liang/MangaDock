import Foundation

/// 资源库卡片的在线状态：探测的节流、熔断和退避都在这里管。
///
/// 3.6 之前是「页面一出现就全量 ping，结果直接覆盖圆点」，两个毛病：
/// 切走页面时探测被取消，取消被记成连不上，回来先闪红；
/// 密码失效时每次出现都撞一次 401，NAS 的自动封锁和公益站的
/// 风控数的正是失败登录次数，反复切页面能自己把自己封了。
///
/// 现在的规则：
/// - 自动探测每台服务器至少隔 5 分钟，窗口内切页面零请求；
/// - 连续失败按 1→2→4…分钟退避，封顶 15 分钟；
/// - 拿到 401/403 立刻熔断：不再自动探测，圆点变橙「凭据有问题」，
///   改完凭据或手动下拉刷新才再试一次；
/// - 正常浏览/阅读的成功请求直接点绿（`markOnline`），
///   探测只在没有近期成功流量时补位；
/// - 被取消的探测不写结果，圆点保持上次状态。
@MainActor
final class ServerStatusStore: ObservableObject {
    static let shared = ServerStatusStore()

    enum Status: Equatable {
        case unknown
        case online
        case offline
        case authFailed
    }

    @Published private(set) var statuses: [String: Status] = [:]
    @Published private(set) var probing: Set<String> = []

    private var lastProbeAt: [String: Date] = [:]
    private var failureStreak: [String: Int] = [:]

    func status(for id: String) -> Status { statuses[id] ?? .unknown }

    /// 备份恢复后调用：账号与凭据可能已换，旧的熔断/退避状态作废，
    /// 恢复出的凭据重新获得自动探测机会（与 ABSStatusStore.resetAll 同口径）
    func resetAll() {
        statuses = [:]
        probing = []
        lastProbeAt = [:]
        failureStreak = [:]
    }

    /// 正常流量（打开服务器浏览页等）成功了，直接点绿并刷新节流时钟。
    func markOnline(_ id: String) {
        statuses[id] = .online
        failureStreak[id] = 0
        lastProbeAt[id] = Date()
    }

    /// 距上次探测至少隔多久才自动重测。成功/未知 5 分钟；
    /// 连续失败退避：1、2、4、8、15 分钟封顶。
    nonisolated static func probeInterval(failureStreak: Int) -> TimeInterval {
        guard failureStreak > 0 else { return 300 }
        return min(900, 60 * pow(2, Double(min(failureStreak - 1, 4))))
    }

    /// 探测到期的一批账号。`force`（下拉刷新）无视节流和熔断，
    /// 但仍尊重「正在探的别重复探」。
    func probe(accounts: [AppStore.AccountRef], store: AppStore, force: Bool) async {
        let now = Date()
        let due = accounts.filter { account in
            if probing.contains(account.id) { return false }
            if force { return true }
            if statuses[account.id] == .authFailed { return false }
            guard let last = lastProbeAt[account.id] else { return true }
            let interval = Self.probeInterval(failureStreak: failureStreak[account.id] ?? 0)
            return now.timeIntervalSince(last) >= interval
        }
        guard !due.isEmpty else { return }

        for account in due { probing.insert(account.id) }
        defer { for account in due { probing.remove(account.id) } }

        // 并发上限 4，和新话检查一个量级，别一口气把请求全砸出去
        await withTaskGroup(of: (String, AppStore.AccountPingResult).self) { group in
            var iterator = due.makeIterator()
            func enqueueNext() {
                guard let account = iterator.next() else { return }
                group.addTask { (account.id, await store.pingAccount(account)) }
            }
            for _ in 0..<min(4, due.count) { enqueueNext() }
            for await (id, result) in group {
                // 页面切走了探测被取消：结果作废，圆点保持上次状态，
                // 别再出现「先红后绿」。
                if !Task.isCancelled { apply(result, to: id) }
                enqueueNext()
            }
        }
    }

    private func apply(_ result: AppStore.AccountPingResult, to id: String) {
        lastProbeAt[id] = Date()
        switch result {
        case .online:
            statuses[id] = .online
            failureStreak[id] = 0
        case .authFailed:
            statuses[id] = .authFailed
            failureStreak[id] = 0
        case .offline:
            statuses[id] = .offline
            failureStreak[id] = (failureStreak[id] ?? 0) + 1
        }
    }

    /// 账号删了：状态一并清掉。
    func forget(_ id: String) {
        statuses[id] = nil
        lastProbeAt[id] = nil
        failureStreak[id] = nil
    }

    /// 账号刚编辑过：清掉熔断和节流，下次出现立刻重测。
    func resetAfterEdit(_ id: String) {
        if statuses[id] == .authFailed { statuses[id] = .unknown }
        lastProbeAt[id] = nil
        failureStreak[id] = 0
    }
}
