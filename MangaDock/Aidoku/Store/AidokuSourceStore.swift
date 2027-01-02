import Foundation

// MARK: - 图源书架条目
//
// 图源漫画的身份是 sourceID + mangaKey，不塞现有 URL 书架体系，
// 单独存一份。进度记到章节 + 页码。
struct AidokuShelfEntry: Codable, Identifiable, Hashable {
    var sourceID: String
    var mangaKey: String
    var title: String
    var cover: String?
    var chapterKey: String?
    var chapterTitle: String?
    var page: Int = 0
    var updatedAt: Date = Date()

    var id: String { sourceID + "|" + mangaKey }
}

// MARK: - 图源管理
//
// 已安装源与书架都用 Codable JSON 文件存 Application Support，
// 简单可靠，备份/迁移也容易。源文件在
// Application Support/AidokuSources/<id>/{main.wasm,icon.png,filters.json}。

@MainActor
final class AidokuSourceStore: ObservableObject {
    static let shared = AidokuSourceStore()
    static let defaultListURLString =
        "https://aidoku-community.github.io/sources/index.min.json"
    /// 内置源列表（Yuan 定）：添加图源页一键切换。
    static let builtinLists: [(name: String, url: String)] = [
        ("社区列表", defaultListURLString),
        ("MIWU", "https://raw.githubusercontent.com/kar-liang/MangaDock/main/aidoku-sources/index.json"),
    ]

    @Published private(set) var installed: [InstalledAidokuSource] = []
    @Published private(set) var shelf: [AidokuShelfEntry] = []
    @Published private(set) var privateShelf: [AidokuShelfEntry] = []

    private var runners: [String: AidokuSourceRunner] = [:]
    private var lastProgressSave = Date.distantPast

    private init() {
        installed = Self.loadJSON([InstalledAidokuSource].self,
                                  file: "installed.json") ?? []
        shelf = Self.loadJSON([AidokuShelfEntry].self,
                              file: "shelf.json") ?? []
        privateShelf = Self.loadJSON([AidokuShelfEntry].self,
                                     file: "private-shelf.json") ?? []
    }

    // MARK: 源列表与安装

    func fetchIndex(listURL: URL) async throws -> [AidokuIndexEntry] {
        let cacheKey = "index|\(listURL.absoluteString)"
        if let cached = AidokuDataCache.shared.read(
            Data.self, key: cacheKey, maxAge: 3600),
           let parsed = try? AidokuSourceIndex.parse(cached) {
            return parsed.sources
        }
        var request = URLRequest(url: listURL)
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw AidokuError.network("源列表 HTTP \(http.statusCode)")
        }
        AidokuDataCache.shared.write(data, key: cacheKey)
        return try AidokuSourceIndex.parse(data).sources
    }

    func installedVersion(of sourceID: String) -> Int? {
        installed.first(where: { $0.id == sourceID })?.version
    }

    func install(entry: AidokuIndexEntry, listURL: URL) async throws {
        guard entry.isSupported else {
            throw AidokuError.unsupportedSource(
                "这个源需要 Aidoku API \(entry.minAppVersion ?? "?")，当前宿主只支持 0.7，暂不支持")
        }
        guard let downloadURL = entry.resolvedDownloadURL(listURL: listURL)
        else {
            throw AidokuError.invalidPackage("下载地址无效")
        }
        var request = URLRequest(url: downloadURL)
        request.timeoutInterval = 60
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw AidokuError.network("下载源包 HTTP \(http.statusCode)")
        }
        let contents = try AidokuPackage.extract(
            from: data, expectedID: entry.id)

        let directory = AidokuPaths.sourceDirectory(id: entry.id)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        // 写盘文件名由宿主决定，不用包内条目名，防路径穿越
        try contents.wasm.write(
            to: directory.appendingPathComponent("main.wasm"),
            options: .atomic)
        if let icon = contents.icon {
            try? icon.write(
                to: directory.appendingPathComponent("icon.png"),
                options: .atomic)
        }
        if let filters = contents.filters {
            try? filters.write(
                to: directory.appendingPathComponent("filters.json"),
                options: .atomic)
        } else {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent("filters.json"))
        }
        // settings.json / source.json 一并落盘：设置页渲染、
        // defaults 默认值注入、listings 都读它们
        if let settings = contents.settings {
            try? settings.write(
                to: directory.appendingPathComponent("settings.json"),
                options: .atomic)
        } else {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent("settings.json"))
        }
        try? contents.manifestData.write(
            to: directory.appendingPathComponent("source.json"),
            options: .atomic)

        // 注入 settings.json 默认值 + languages（只补缺失的键，
        // 更新源时不覆盖用户已改的值）
        AidokuHostDefaults(sourceID: entry.id).injectDefaults(
            settings: contents.settings.map(AidokuSettingItem.parse) ?? [],
            languages: contents.manifest.info.languages)

        let record = InstalledAidokuSource(
            id: entry.id,
            name: contents.manifest.info.name,
            version: contents.manifest.info.version,
            listURLString: listURL.absoluteString,
            baseURLString: contents.manifest.info.urls?.first
                ?? entry.baseURL,
            installedAt: Date())
        installed.removeAll(where: { $0.id == entry.id })
        installed.append(record)
        installed.sort { $0.name < $1.name }
        // 更新后旧 runner 的 wasm 已过期，丢弃重建
        runners.removeValue(forKey: entry.id)
        saveInstalled()
        AppLog.info(.aidoku,
                    "已安装图源 \(record.name) v\(record.version)（\(record.id)）")
    }

    func remove(sourceID: String) {
        installed.removeAll(where: { $0.id == sourceID })
        runners.removeValue(forKey: sourceID)
        // defaults 一并清掉（含 Keychain 里的凭据类键），
        // 删了源还留着 token 没道理
        AidokuHostDefaults(sourceID: sourceID).removeAll()
        try? FileManager.default.removeItem(
            at: AidokuPaths.sourceDirectory(id: sourceID))
        saveInstalled()
        AppLog.info(.aidoku, "已删除图源 \(sourceID)")
    }

    func runner(for sourceID: String) throws -> AidokuSourceRunner {
        if let runner = runners[sourceID] { return runner }
        guard let source = installed.first(where: { $0.id == sourceID })
        else {
            throw AidokuError.message("图源未安装")
        }
        AppLog.breadcrumb(.aidoku, "创建图源 runner \(source.name)（\(sourceID)）")
        // 兜底注入默认值（只补缺失键）：P1 之前安装的源更新后
        // 第一次跑起来时，settings 默认值也要在
        AidokuHostDefaults(sourceID: sourceID).injectDefaults(
            settings: source.settings,
            languages: source.manifest?.info.languages)
        let runner = AidokuSourceRunner(source: source)
        runners[sourceID] = runner
        return runner
    }

    // MARK: 书架与进度

    /// 主书架或隐私书架里有都算已加入：隐私里的漫画详情页不该再显示
    /// 「加入书架」，进度也要照常记（Yuan 2027-01-02 报）。
    func isOnShelf(sourceID: String, mangaKey: String) -> Bool {
        shelf.contains(where: {
            $0.sourceID == sourceID && $0.mangaKey == mangaKey
        }) || privateShelf.contains(where: {
            $0.sourceID == sourceID && $0.mangaKey == mangaKey
        })
    }

    func toggleShelf(sourceID: String, manga: AidokuManga) {
        if isOnShelf(sourceID: sourceID, mangaKey: manga.key) {
            shelf.removeAll(where: {
                $0.sourceID == sourceID && $0.mangaKey == manga.key
            })
            AppLog.breadcrumb(.aidoku, "移出书架 \(manga.title)（\(sourceID)）")
        } else {
            shelf.insert(AidokuShelfEntry(
                sourceID: sourceID, mangaKey: manga.key,
                title: manga.title, cover: manga.cover), at: 0)
            AppLog.breadcrumb(.aidoku, "加入书架 \(manga.title)（\(sourceID)）")
        }
        saveShelf()
    }

    /// 主书架长按移除用：只删条目（连同进度），不动图源本身。
    func removeShelfEntry(sourceID: String, mangaKey: String) {
        shelf.removeAll(where: {
            $0.sourceID == sourceID && $0.mangaKey == mangaKey
        })
        saveShelf()
    }

    func progress(sourceID: String, mangaKey: String) -> AidokuShelfEntry? {
        shelf.first(where: {
            $0.sourceID == sourceID && $0.mangaKey == mangaKey
        }) ?? privateShelf.first(where: {
            $0.sourceID == sourceID && $0.mangaKey == mangaKey
        })
    }

    /// 记录阅读进度。只更新已手动加入书架的条目（含隐私书架），
    /// 不自动进书架（Yuan 2026-12-30 定）。写盘节流 2 秒。
    func recordProgress(sourceID: String, manga: AidokuManga,
                        chapter: AidokuChapter, page: Int) {
        func update(_ list: inout [AidokuShelfEntry]) -> Bool {
            guard let index = list.firstIndex(where: {
                $0.sourceID == sourceID && $0.mangaKey == manga.key
            }) else { return false }
            list[index].title = manga.title
            if let cover = manga.cover { list[index].cover = cover }
            list[index].chapterKey = chapter.key
            list[index].chapterTitle = chapter.displayTitle
            list[index].page = page
            list[index].updatedAt = Date()
            let entry = list.remove(at: index)
            list.insert(entry, at: 0)
            return true
        }
        let inPrivate = !update(&shelf) && update(&privateShelf)
        if Date().timeIntervalSince(lastProgressSave) > 2 {
            lastProgressSave = Date()
            saveShelf()
            if inPrivate {
                Self.saveJSON(privateShelf, file: "private-shelf.json")
            }
        }
    }

    // MARK: 持久化

    private func saveInstalled() {
        Self.saveJSON(installed, file: "installed.json")
    }

    /// 隐藏进隐私空间：从书架移到私密列表。
    func hideToPrivate(sourceID: String, mangaKey: String) {
        guard let index = shelf.firstIndex(where: {
            $0.sourceID == sourceID && $0.mangaKey == mangaKey
        }) else { return }
        let entry = shelf.remove(at: index)
        privateShelf.insert(entry, at: 0)
        saveShelf()
        Self.saveJSON(privateShelf, file: "private-shelf.json")
    }

    func restoreFromPrivate(sourceID: String, mangaKey: String) {
        guard let index = privateShelf.firstIndex(where: {
            $0.sourceID == sourceID && $0.mangaKey == mangaKey
        }) else { return }
        let entry = privateShelf.remove(at: index)
        shelf.insert(entry, at: 0)
        saveShelf()
        Self.saveJSON(privateShelf, file: "private-shelf.json")
    }

    func removePrivateEntry(sourceID: String, mangaKey: String) {
        privateShelf.removeAll(where: {
            $0.sourceID == sourceID && $0.mangaKey == mangaKey
        })
        Self.saveJSON(privateShelf, file: "private-shelf.json")
    }

    private func saveShelf() {
        Self.saveJSON(shelf, file: "shelf.json")
    }

    private static func fileURL(_ name: String) -> URL {
        AidokuPaths.rootDirectory.appendingPathComponent(name)
    }

    private static func loadJSON<T: Decodable>(_ type: T.Type,
                                               file: String) -> T? {
        guard let data = try? Data(contentsOf: fileURL(file)) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func saveJSON<T: Encodable>(_ value: T, file: String) {
        do {
            try FileManager.default.createDirectory(
                at: AidokuPaths.rootDirectory,
                withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(value)
            try data.write(to: fileURL(file), options: .atomic)
        } catch {
            AppLog.warn(.aidoku,
                        "保存 \(file) 失败：\(error.localizedDescription)")
        }
    }
}
