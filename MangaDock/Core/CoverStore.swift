import Foundation
import UIKit
import Combine

extension Notification.Name {
    /// Posted when a user-chosen cover is added, removed or pulled from sync,
    /// so visible grid cells reload their image.
    static let coversDidChange = Notification.Name("mangadock.coversDidChange")
}

/// Builds and caches grid thumbnails. Covers come from three places, cheapest first:
/// a locally cached archive, the first image of a folder, or a byte-range read of
/// the remote CBZ (no full download just to show a cover).
enum CoverBuilder {
    static let maxPixel: CGFloat = 640

    static func make(for item: WebDAVItem, client: RemoteClient) async -> UIImage? {
        // Komga 有现成的系列/单本缩略图，直接用它，别再走"取第一页"
        if item.url.scheme == "komga" {
            let kind = item.isDirectory ? "series" : "book"
            guard let id = KomgaClient.bookID(from: item.url) else { return nil }
            guard let url = URL(string: "komga://cover/\(kind)/\(id)"),
                  let data = try? await client.data(for: url) else { return nil }
            return UIImage(data: data)
        }

        if item.isImage {
            var data = CacheManager.pageData(for: item.url)
            if data == nil {
                data = try? await client.data(for: item.url)
            }
            guard let data else { return nil }
            return await decode(data)
        }

        if item.isArchive {
            if CacheManager.hasArchive(for: item.url) {
                let local = CacheManager.archiveURL(for: item.url)
                return await Task.detached(priority: .utility) { () -> UIImage? in
                    guard let archive = try? ZipArchive(fileURL: local) else { return nil }
                    let pages = archive.entries
                        .filter { PageFiles.isPageFile($0.name) }
                        .sorted { NaturalSort.less($0.name, $1.name) }
                    guard let first = pages.first,
                          let data = try? archive.data(for: first) else { return nil }
                    return ImageDecoder.downsample(data, maxPixelSize: CoverBuilder.maxPixel)
                }.value
            }
            guard let webdav = client as? WebDAVClient else { return nil }
            return await RemoteZip.cover(for: item.url, client: webdav, maxPixel: maxPixel)
        }

        if item.isPDF {
            // No byte-range trick for PDF — only a locally cached copy can be rendered.
            guard CacheManager.hasArchive(for: item.url) else { return nil }
            let local = CacheManager.archiveURL(for: item.url)
            return await Task.detached(priority: .utility) { () -> UIImage? in
                guard let source = try? PDFComicSource(fileURL: local),
                      let data = try? await source.pageData(at: 0) else { return nil }
                return ImageDecoder.downsample(data, maxPixelSize: CoverBuilder.maxPixel)
            }.value
        }

        if item.isDirectory {
            // 目录内容可能刚被系列页列过，先查缓存
            var children = await MainActor.run { FolderLoader.cachedItems(for: item.requestURL) }
            if children == nil {
                children = try? await client.list(item.requestURL)
                if let children {
                    await MainActor.run { FolderLoader.store(children, for: item.requestURL) }
                }
            }
            guard let children else { return nil }
            if let firstImage = children.first(where: { !$0.isDirectory && $0.isImage }) {
                guard let data = try? await client.data(for: firstImage.url) else { return nil }
                return await decode(data)
            }
            if let firstArchive = children.first(where: { !$0.isDirectory && $0.isArchive }) {
                return await make(for: firstArchive, client: client)
            }
        }
        return nil
    }

    private static func decode(_ data: Data) async -> UIImage? {
        await Task.detached(priority: .utility) {
            ImageDecoder.downsample(data, maxPixelSize: CoverBuilder.maxPixel)
        }.value
    }
}

@MainActor
final class CoverStore: ObservableObject {
    static let shared = CoverStore()

    /// 正在加载的封面数。RootView 用它判断「书架封面是否都加载完」，
    /// 归零前启动加载圈一直挂着，避免封面还是灰块时加载圈就消失。
    @Published private(set) var pendingLoads = 0

    private var images: [String: UIImage] = [:]
    private var inFlight: Set<String> = []
    /// 已经在后台排队的系列，避免每次重新进格子都排一次
    private var backfillQueued: Set<String> = []
    /// 本次运行已换上 Bangumi 封面的系列，不再重复拉取/写盘
    private var bangumiCoverApplied: Set<String> = []
    /// 上次补封面尝试时间：失败后冷却 10 分钟再试，避免每次进格子都打请求
    private var bangumiBackfillAttemptedAt: [String: Date] = [:]

    func image(for item: WebDAVItem) -> UIImage? {
        images[item.id]
    }

    func load(_ item: WebDAVItem, client: RemoteClient) async {
        let key = item.id
        if images[key] != nil {
            // 内存里已有封面也要给 Bangumi 补封面留机会：详情页刚匹配上
            // 条目时书架格子早就加载完了，不补这一下封面永远不同步
            // （Yuan 2026-12-31 真机报：详情已匹配、书架还是首图封面）
            scheduleBangumiBackfill(for: item)
            return
        }
        if inFlight.contains(key) { return }

        // Nothing to cover for unsupported files.
        guard item.isImage || item.isArchive || item.isDirectory else { return }

        inFlight.insert(key)
        pendingLoads += 1
        defer {
            inFlight.remove(key)
            pendingLoads -= 1
        }

        // ① 本地缓存最先 —— 上次存的很可能已经是 Bangumi 封面，
        //    必须先上，否则冷启动时会卡在 Bangumi 的网络请求上（本地明明有图）。
        if let cached = CacheManager.coverData(key: key), let image = UIImage(data: cached) {
            images[key] = image
            scheduleBangumiBackfill(for: item)
            return
        }

        // ② 没缓存：先让 Bangumi 去后台排队，同时立刻用本地/远程生成封面顶上
        scheduleBangumiBackfill(for: item)
        guard let image = await CoverBuilder.make(for: item, client: client) else { return }
        images[key] = image
        if let data = image.jpegData(compressionQuality: 0.82) {
            CacheManager.storeCover(data, key: key)
        }
        scheduleBangumiBackfill(for: item)
    }

    /// 书架上的书第一次出现时可能还没匹配过 Bangumi 条目。
    /// 这里在后台排队搜一次，命中后直接换上封面并通知格子刷新。
    /// 详情页匹配/更换条目后也调这里，把书架封面同步过去；
    /// 更换条目时 force 跳过已应用/冷却记录。
    func scheduleBangumiBackfill(for item: WebDAVItem, force: Bool = false) {
        guard BangumiClient.shared.isEnabled else { return }
        guard !hasCustomCover(for: item) else { return }
        let seriesURL = item.url.absoluteString
        guard !backfillQueued.contains(seriesURL) else { return }
        if !force {
            guard !bangumiCoverApplied.contains(seriesURL) else { return }
            if let last = bangumiBackfillAttemptedAt[seriesURL],
               Date().timeIntervalSince(last) < 600 { return }
        }
        backfillQueued.insert(seriesURL)
        bangumiBackfillAttemptedAt[seriesURL] = Date()

        Task {
            defer { backfillQueued.remove(seriesURL) }

            if BangumiClient.shared.cachedSubject(forSeriesURL: seriesURL) == nil {
                if let linkedID = BangumiClient.shared.linkedSubjectID(for: seriesURL) {
                    // 已匹配但详情缓存不在本地（手动关联会清缓存）：
                    // 直接拉详情。走 enqueueResolve 会因映射已存在返回
                    // false，封面就永远补不上
                    _ = await BangumiClient.shared.detail(id: linkedID)
                } else {
                    // 还没匹配过：先排队搜一次
                    let matched = await BangumiClient.shared
                        .enqueueResolve(name: item.displayName, seriesURL: seriesURL).value
                    guard matched else { return }
                }
            }
            guard let cover = await BangumiClient.shared.coverImage(forSeriesURL: seriesURL) else {
                return
            }
            let key = item.id
            images[key] = cover
            bangumiCoverApplied.insert(seriesURL)
            if let data = cover.jpegData(compressionQuality: 0.82) {
                CacheManager.storeCover(data, key: key)
            }
            NotificationCenter.default.post(name: .coversDidChange, object: nil)
        }
    }

    /// 长按菜单「使用 Bangumi 封面」：手动把这本的封面换成 Bangumi 的，
    /// 与自定义封面互补——选了它就摘掉自定义标记，之后由补封面逻辑
    /// 维护（详情页更换条目也会跟着换）。还没匹配上条目时先自动搜一次；
    /// 搜不到返回 false，调用方弹手动关联列表让用户挑。
    @discardableResult
    func applyBangumiCover(for item: WebDAVItem) async -> Bool {
        guard BangumiClient.shared.isEnabled else { return false }
        let seriesURL = item.url.absoluteString
        if BangumiClient.shared.cachedSubject(forSeriesURL: seriesURL) == nil {
            if let linkedID = BangumiClient.shared.linkedSubjectID(for: seriesURL) {
                _ = await BangumiClient.shared.detail(id: linkedID)
            } else {
                _ = await BangumiClient.shared.subject(
                    forSeriesNamed: item.displayName, seriesURL: seriesURL)
            }
        }
        guard let cover = await BangumiClient.shared.coverImage(forSeriesURL: seriesURL) else {
            return false
        }
        let key = item.id
        images[key] = cover
        bangumiCoverApplied.insert(seriesURL)
        bangumiBackfillAttemptedAt[seriesURL] = Date()
        if let data = cover.jpegData(compressionQuality: 0.82) {
            CacheManager.storeCover(data, key: key)
        }
        CacheManager.unmarkManualCover(key: key)
        dropManifest(itemID: key)
        NotificationCenter.default.post(name: .coversDidChange, object: nil)
        return true
    }

    func clearMemory() {
        images.removeAll()
    }

    // MARK: - Custom covers

    /// Covers the user picked themselves, as recorded on disk.
    var customCovers: [CustomCoverEntry] {
        CacheManager.loadCustomCoverManifest()
    }

    func hasCustomCover(for item: WebDAVItem) -> Bool {
        CacheManager.hasManualCover(key: item.id)
    }

    @discardableResult
    func setCustomCover(_ image: UIImage, for item: WebDAVItem) -> UIImage? {
        guard let prepared = Self.normalized(image),
              let data = prepared.jpegData(compressionQuality: 0.86) else { return nil }
        CacheManager.storeCover(data, key: item.id)
        CacheManager.markManualCover(key: item.id)
        recordManifest(itemID: item.id, updatedAt: Date())
        images[item.id] = prepared
        NotificationCenter.default.post(name: .coversDidChange, object: nil)
        return prepared
    }

    func removeCustomCover(for item: WebDAVItem) {
        CacheManager.deleteCover(key: item.id)
        images[item.id] = nil
        dropManifest(itemID: item.id)
        NotificationCenter.default.post(name: .coversDidChange, object: nil)
    }

    /// Stores a cover that arrived from another device. Returns false when the
    /// bytes aren't a usable image.
    @discardableResult
    func adoptSyncedCover(_ data: Data, itemID: String, updatedAt: Date) -> Bool {
        guard let image = UIImage(data: data) else { return false }
        CacheManager.storeCover(data, key: itemID)
        CacheManager.markManualCover(key: itemID)
        recordManifest(itemID: itemID, updatedAt: updatedAt)
        images[itemID] = image
        NotificationCenter.default.post(name: .coversDidChange, object: nil)
        return true
    }

    private func recordManifest(itemID: String, updatedAt: Date) {
        var list = CacheManager.loadCustomCoverManifest()
        list.removeAll { $0.itemID == itemID }
        list.append(CustomCoverEntry(itemID: itemID,
                                     hash: CacheManager.hash(itemID),
                                     updatedAt: updatedAt))
        CacheManager.saveCustomCoverManifest(list)
    }

    private func dropManifest(itemID: String) {
        var list = CacheManager.loadCustomCoverManifest()
        let before = list.count
        list.removeAll { $0.itemID == itemID }
        guard list.count != before else { return }
        CacheManager.saveCustomCoverManifest(list)
    }

    /// Center-crop to 2:3 and shrink to 600×900 so every card lines up.
    private static func normalized(_ image: UIImage) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let width = CGFloat(cg.width)
        let height = CGFloat(cg.height)
        guard width > 0, height > 0 else { return nil }

        let target: CGFloat = 2.0 / 3.0
        let rect: CGRect
        if width / height > target {
            let newWidth = height * target
            rect = CGRect(x: (width - newWidth) / 2, y: 0, width: newWidth, height: height)
        } else {
            let newHeight = width / target
            rect = CGRect(x: 0, y: (height - newHeight) / 2, width: width, height: newHeight)
        }
        guard let cropped = cg.cropping(to: rect) else { return nil }

        let canvas = CGSize(width: 600, height: 900)
        let source = UIImage(cgImage: cropped)
        return UIGraphicsImageRenderer(size: canvas).image { _ in
            source.draw(in: CGRect(origin: .zero, size: canvas))
        }
    }
}
