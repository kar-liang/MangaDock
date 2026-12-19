import Foundation
import SwiftUI

/// 书架「新话」检测：记住每本书上次看到的章节数，书架检查时发现章节变多了，
/// 封面角标就标「新 N 话」，点进去看过就清零。
///
/// 两份计数：
/// - `latestCounts`：最近一次实际观测到的章节数（书架检查 / 打开系列页时更新）
/// - `seenCounts`：用户上次打开这本书时看到的章节数
/// 新话数 = latest - seen（不为负）。第一次观测到一本书时直接把 seen 对齐到
/// latest —— 不然刚装上新版，整架子书都会挂着「新 120 话」的假角标。
///
/// 只存本地、不进多设备同步：同步文件和 Android 端共用一份格式，
/// 为角标去改同步协议不值得；每台设备各自检查、各自清零即可。
///
/// 不加类级 `@MainActor`（跟 `ShelfStore` / `TranslationService` 一个理由：
/// 视图要在属性初始化器里拿 shared 单例），写状态的方法单独标。
final class SeriesUpdateStore: ObservableObject {
    static let shared = SeriesUpdateStore()

    /// seriesURL → 新话数（只含 >0 的）。书架封面角标读这里。
    @Published private(set) var newCounts: [String: Int] = [:]
    @Published private(set) var isChecking = false

    private var seenCounts: [String: Int] = [:]
    private var latestCounts: [String: Int] = [:]
    private var lastCheckAt: Date?

    private let defaults = UserDefaults.standard
    private let seenKey = "mangadock.series.seenCounts"
    private let latestKey = "mangadock.series.latestCounts"
    private let lastCheckKey = "mangadock.series.lastCheckAt"

    /// 书架自动检查的间隔：进书架时距上次检查不足这么久就跳过，
    /// 免得在几个标签之间来回切就反复打 PROPFIND。
    private static let staleInterval: TimeInterval = 600

    private init() {
        load()
    }

    /// 计数键。同一本书从书架点进去和从资源库点进去，URL 可能差一个尾斜杠，
    /// 归一化掉，免得角标挂在 A 键上、清零清的是 B 键。
    private func key(for url: URL) -> String {
        var text = url.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    func newCount(for url: URL) -> Int {
        newCounts[key(for: url)] ?? 0
    }

    /// 章节数的口径必须和 SeriesView 一致（目录 + 压缩包 + PDF），
    /// 不然两边数的不是同一个东西，角标会乱跳。
    static func chapterCount(of items: [WebDAVItem]) -> Int {
        items.filter { $0.isDirectory || $0.isArchive || $0.isPDF }.count
    }

    /// 记录一次实际观测到的章节数。
    /// - Parameter markSeen: 用户正在看这本书（打开了系列页）时为 true，
    ///   新话数随即清零。
    @MainActor
    func recordObserved(series url: URL, chapterCount: Int, markSeen: Bool) {
        let key = key(for: url)
        let firstTime = latestCounts[key] == nil
        latestCounts[key] = chapterCount
        if markSeen || firstTime {
            seenCounts[key] = chapterCount
        }
        // 章节变少（服务器删章/换源）时把 seen 一起降下来，
        // 不然之后涨回原来的数也报不出新话。
        if let seen = seenCounts[key], seen > chapterCount {
            seenCounts[key] = chapterCount
        }
        recompute()
        save()
    }

    /// 书架出现时调用：没到间隔就跳过。
    @MainActor
    func checkIfStale(entries: [ShelfEntry], client: @MainActor (URL) -> RemoteClient?) async {
        if let lastCheckAt, Date().timeIntervalSince(lastCheckAt) < Self.staleInterval {
            return
        }
        await check(entries: entries, client: client)
    }

    /// 检查书架里所有目录型条目的章节数（下拉刷新走这个，强制查）。
    ///
    /// 并发上限 4：PROPFIND 在大目录上要一两秒，串行查一架子书太慢；
    /// 全并发又会把服务器和网络打满。查到的目录顺手回填 FolderLoader
    /// 缓存，点进系列页时不用再等一遍网络。
    @MainActor
    func check(entries: [ShelfEntry], client: @MainActor (URL) -> RemoteClient?) async {
        guard !isChecking else { return }
        let series: [(item: WebDAVItem, client: RemoteClient)] = entries.compactMap { entry in
            guard let item = entry.item, item.isDirectory,
                  let remote = client(item.requestURL) else { return nil }
            return (item, remote)
        }
        guard !series.isEmpty else { return }

        isChecking = true
        defer { isChecking = false }

        await withTaskGroup(of: (WebDAVItem, [WebDAVItem])?.self) { group in
            var pending = series[...]
            func addNext() -> Bool {
                guard let next = pending.first else { return false }
                pending = pending.dropFirst()
                group.addTask {
                    guard let items = try? await next.client.list(next.item.requestURL) else {
                        return nil
                    }
                    return (next.item, items)
                }
                return true
            }

            for _ in 0..<4 { if !addNext() { break } }
            for await result in group {
                if let (item, items) = result {
                    FolderLoader.store(items, for: item.requestURL)
                    recordObserved(series: item.url,
                                   chapterCount: Self.chapterCount(of: items),
                                   markSeen: false)
                }
                _ = addNext()
            }
        }

        lastCheckAt = Date()
        save()
    }

    // MARK: - 持久化

    private func recompute() {
        var result: [String: Int] = [:]
        for (key, latest) in latestCounts {
            let fresh = latest - (seenCounts[key] ?? latest)
            if fresh > 0 { result[key] = fresh }
        }
        newCounts = result
    }

    private func save() {
        if let data = try? JSONEncoder().encode(seenCounts) {
            defaults.set(data, forKey: seenKey)
        }
        if let data = try? JSONEncoder().encode(latestCounts) {
            defaults.set(data, forKey: latestKey)
        }
        if let lastCheckAt {
            defaults.set(lastCheckAt.timeIntervalSince1970, forKey: lastCheckKey)
        }
    }

    private func load() {
        if let data = defaults.data(forKey: seenKey),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
            seenCounts = decoded
        }
        if let data = defaults.data(forKey: latestKey),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
            latestCounts = decoded
        }
        let stamp = defaults.double(forKey: lastCheckKey)
        if stamp > 0 {
            lastCheckAt = Date(timeIntervalSince1970: stamp)
        }
        recompute()
    }

    /// 备份恢复后重读（先清旧值，键被删时不留残留）
    func reload() {
        seenCounts = [:]
        latestCounts = [:]
        lastCheckAt = nil
        load()
    }
}
