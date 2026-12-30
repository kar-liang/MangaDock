import Foundation

// MARK: - 图源运行器
//
// 一个已安装源对应一个 runner：持有 Wasm3 runtime + 宿主上下文，
// 所有 WASM 调用在专属串行队列上执行（net.send 会同步阻塞等网络，
// 串行也天然满足请求限流）。UI 侧只用 async 接口。
//
// 结果返回协议（aidoku-rs register_source 宏）：导出函数返回一个
// guest 内存指针，指向 [len: i32][cap: i32][postcard 数据...]，
// len 是含 8 字节头的总长；len == -1 时是错误消息，
// 布局为 [-1][cap][realLen][utf8 消息]。读完必须调 free_result。
// 返回负数（非指针）是错误码。

final class AidokuSourceRunner {
    let sourceID: String
    let sourceName: String
    private let wasmURL: URL
    private let baseURLString: String?
    private let context: AidokuHostContext
    private let executor: AidokuWasmExecutor

    // 以下只在 executor 线程上访问
    private var wasm: OpaquePointer?
    private var wasmBytes: UnsafeMutablePointer<UInt8>?
    private var wasmByteCount = 0
    private var loadError: Error?
    private var imageRequestUnsupported = false

    /// 图片缓存全局共享（内存+磁盘），不随 runner 重建丢失。
    private let imageCache = AidokuImageCache.shared

    init(source: InstalledAidokuSource) {
        self.sourceID = source.id
        self.sourceName = source.name
        self.wasmURL = source.wasmURL
        self.baseURLString = source.baseURLString
        self.context = AidokuHostContext(sourceID: source.id)
        self.executor = AidokuWasmExecutor(name: "mangadock.aidoku.\(source.id)")
    }

    deinit {
        // 先停执行线程再释放 runtime：deinit 能走到说明没有排队/运行中
        // 的 job 持有 self（job 闭包捕获 runner），线程此时空闲。
        executor.shutdown()
        if let wasm {
            aidoku_wasm_free(wasm)
        }
        wasmBytes?.deallocate()
    }

    // MARK: - 对外 async 接口

    private struct SearchCache: Codable {
        var entries: [AidokuManga]
        var hasNextPage: Bool
    }

    func search(query: String?, page: Int,
                filters: [AidokuFilterValue],
                forceRefresh: Bool = false) async throws
        -> (entries: [AidokuManga], hasNextPage: Bool) {
        let cacheKey = "search|\(sourceID)|\(query ?? "")|\(page)|"
            + filters.map { String(describing: $0) }.joined(separator: ",")
        // 列表永久缓存（Yuan 定）：新内容靠下拉刷新强制现拉
        if !forceRefresh,
           let cached = AidokuDataCache.shared.readStale(
               SearchCache.self, key: cacheKey) {
            return (cached.entries, cached.hasNextPage)
        }
        do {
            let result = try await searchUncached(
                query: query, page: page, filters: filters)
            AidokuDataCache.shared.write(
                SearchCache(entries: result.entries,
                            hasNextPage: result.hasNextPage),
                key: cacheKey)
            return result
        } catch {
            if let stale = AidokuDataCache.shared.readStale(
                SearchCache.self, key: cacheKey) {
                return (stale.entries, stale.hasNextPage)
            }
            throw error
        }
    }

    private func searchUncached(query: String?, page: Int,
                                filters: [AidokuFilterValue]) async throws
        -> (entries: [AidokuManga], hasNextPage: Bool) {
        try await run { runner in
            // query 是裸字符串缓冲（空串 = 无查询，源内 read_string
            // 对空串返回 None，走筛选路径——探针验证）
            let queryRID = runner.context.descriptors.put(
                .buffer(Data((query ?? "").utf8)))
            let filtersRID = runner.context.descriptors.put(
                .buffer(AidokuFilterValue.encodeList(filters)))
            defer {
                runner.context.descriptors.remove(queryRID)
                runner.context.descriptors.remove(filtersRID)
            }
            let data = try runner.callExport(
                "get_search_manga_list",
                args: [queryRID, Int32(page), filtersRID])
            var reader = PostcardReader(data)
            let count = try reader.varint()
            guard count <= UInt64(reader.remaining) else {
                throw AidokuError.message("图源返回数据损坏（列表长度异常）")
            }
            var entries: [AidokuManga] = []
            for _ in 0..<count {
                entries.append(try AidokuManga.postcardDecoded(from: &reader))
            }
            let hasNext = try reader.boolean()
            return (entries, hasNext)
        }
    }

    /// 详情+章节缓存（不看时效）：详情页先渲染它，再后台刷新。
    func cachedManga(key: String) -> AidokuManga? {
        AidokuDataCache.shared.readStale(
            AidokuManga.self, key: "manga|\(sourceID)|\(key)")
    }

    func mangaUpdate(_ manga: AidokuManga, needsDetails: Bool,
                     needsChapters: Bool) async throws -> AidokuManga {
        let updated = try await mangaUpdateUncached(
            manga, needsDetails: needsDetails, needsChapters: needsChapters)
        if needsChapters {
            AidokuDataCache.shared.write(
                updated, key: "manga|\(sourceID)|\(manga.key)")
        }
        return updated
    }

    private func mangaUpdateUncached(_ manga: AidokuManga,
                                     needsDetails: Bool,
                                     needsChapters: Bool) async throws
        -> AidokuManga {
        try await run { runner in
            let rid = runner.context.descriptors.put(
                .buffer(manga.postcardEncoded()))
            defer { runner.context.descriptors.remove(rid) }
            let data = try runner.callExport(
                "get_manga_update",
                args: [rid, needsDetails ? 1 : 0, needsChapters ? 1 : 0])
            var reader = PostcardReader(data)
            let updated = try AidokuManga.postcardDecoded(from: &reader)
            return manga.merged(withDetails: updated)
        }
    }

    func pageList(manga: AidokuManga,
                  chapter: AidokuChapter) async throws -> [AidokuPage] {
        let cacheKey = "pages|\(sourceID)|\(manga.key)|\(chapter.key)"
        if let cached = AidokuDataCache.shared.read(
            [AidokuPage].self, key: cacheKey, maxAge: 24 * 3600) {
            return cached
        }
        do {
            let pages = try await pageListUncached(
                manga: manga, chapter: chapter)
            AidokuDataCache.shared.write(pages, key: cacheKey)
            return pages
        } catch {
            if let stale = AidokuDataCache.shared.readStale(
                [AidokuPage].self, key: cacheKey) {
                return stale
            }
            throw error
        }
    }

    private func pageListUncached(manga: AidokuManga,
                                  chapter: AidokuChapter) async throws
        -> [AidokuPage] {
        try await run { runner in
            var mangaNoChapters = manga
            mangaNoChapters.chapters = nil
            let mangaRID = runner.context.descriptors.put(
                .buffer(mangaNoChapters.postcardEncoded()))
            let chapterRID = runner.context.descriptors.put(
                .buffer(chapter.postcardEncoded()))
            defer {
                runner.context.descriptors.remove(mangaRID)
                runner.context.descriptors.remove(chapterRID)
            }
            let data = try runner.callExport(
                "get_page_list", args: [mangaRID, chapterRID])
            var reader = PostcardReader(data)
            let count = try reader.varint()
            guard count <= UInt64(reader.remaining) else {
                throw AidokuError.message("图源返回数据损坏（页数异常）")
            }
            var pages: [AidokuPage] = []
            for _ in 0..<count {
                pages.append(try AidokuPage.postcardDecoded(from: &reader))
            }
            return pages
        }
    }

    /// basic 登录（P3）：调源导出 handle_basic_login，
    /// 三个参数都是 postcard String 描述符，返回 Result<bool>。
    /// 源没实现这个导出时明确报错（不崩、不假装成功）；
    /// 源带消息的失败由 callExport 转成 sourceError 透传。
    /// 持久化不在这里做，成功落盘走 AidokuBasicLoginFlow。
    func handleBasicLogin(key: String, username: String,
                          password: String) async throws -> Bool {
        do {
            return try await run { runner in
                let keyRID = runner.context.descriptors.put(
                    .buffer(AidokuBasicLoginCodec.encodeParameter(key)))
                let usernameRID = runner.context.descriptors.put(
                    .buffer(AidokuBasicLoginCodec
                        .encodeParameter(username)))
                let passwordRID = runner.context.descriptors.put(
                    .buffer(AidokuBasicLoginCodec
                        .encodeParameter(password)))
                defer {
                    runner.context.descriptors.remove(keyRID)
                    runner.context.descriptors.remove(usernameRID)
                    runner.context.descriptors.remove(passwordRID)
                }
                let data = try runner.callExport(
                    "handle_basic_login",
                    args: [keyRID, usernameRID, passwordRID])
                return try AidokuBasicLoginCodec.decodeResult(data)
            }
        } catch {
            if AidokuBasicLoginCodec.isUnimplemented(
                errorDescription: error.localizedDescription) {
                throw AidokuError.unsupportedSource(
                    "这个图源未实现账号密码登录（handle_basic_login）")
            }
            throw error
        }
    }

    /// web 登录（P5）：调源导出
    /// handle_web_login(key, keys, values) -> Result<bool>，
    /// cookies 是网页登录后 WebView 里的 cookie 键值对。
    /// 持久化不在这里做，成功落盘走 AidokuLoginState。
    func handleWebLogin(key: String,
                        cookies: [String: String]) async throws -> Bool {
        do {
            return try await run { runner in
                let encoded = AidokuWebLoginCodec.encodeCookies(cookies)
                let keyRID = runner.context.descriptors.put(
                    .buffer(AidokuBasicLoginCodec.encodeParameter(key)))
                let keysRID = runner.context.descriptors.put(
                    .buffer(encoded.keys))
                let valuesRID = runner.context.descriptors.put(
                    .buffer(encoded.values))
                defer {
                    runner.context.descriptors.remove(keyRID)
                    runner.context.descriptors.remove(keysRID)
                    runner.context.descriptors.remove(valuesRID)
                }
                let data = try runner.callExport(
                    "handle_web_login",
                    args: [keyRID, keysRID, valuesRID])
                return try AidokuBasicLoginCodec.decodeResult(data)
            }
        } catch {
            if AidokuWebLoginCodec.isUnimplemented(
                errorDescription: error.localizedDescription) {
                throw AidokuError.unsupportedSource(
                    "这个图源未实现网页登录（handle_web_login）")
            }
            throw error
        }
    }

    // MARK: - P6：home / 动态设置 / listing / deep link / 通知

    /// 导出不存在（源没实现对应 trait）时 trap 消息带导出名，
    /// 与登录流同一判据；其他错误照常抛，不冒充未实现。
    private static func isUnimplementedExport(
        _ name: String, error: Error) -> Bool {
        let lowered = error.localizedDescription.lowercased()
        return lowered.contains(name) && lowered.contains("not found")
    }

    /// 首页布局（get_home）。源没实现 Home trait 返回 nil，
    /// UI 显示未提供首页，不报错。
    func home() async throws -> AidokuHomeLayout? {
        let cacheKey = "home|\(sourceID)"
        if let cached = AidokuDataCache.shared.read(
            Data.self, key: cacheKey, maxAge: 600) {
            var reader = PostcardReader(cached)
            if let layout = try? AidokuHomeLayout
                .postcardDecoded(from: &reader) {
                return layout
            }
        }
        do {
            return try await run { runner in
                let data = try runner.callExport("get_home", args: [])
                AidokuDataCache.shared.write(data, key: cacheKey)
                var reader = PostcardReader(data)
                return try AidokuHomeLayout.postcardDecoded(from: &reader)
            }
        } catch {
            if let stale = AidokuDataCache.shared.readStale(
                Data.self, key: cacheKey) {
                var reader = PostcardReader(stale)
                if let layout = try? AidokuHomeLayout
                    .postcardDecoded(from: &reader) {
                    return layout
                }
            }
            if Self.isUnimplementedExport("get_home", error: error) {
                return nil
            }
            throw error
        }
    }

    /// 动态设置（get_settings）。源没实现 DynamicSettings
    /// 返回 nil，设置页只显示静态 settings.json。
    func dynamicSettings() async throws -> [AidokuSettingItem]? {
        let cacheKey = "settings|\(sourceID)"
        if let cached = AidokuDataCache.shared.read(
            Data.self, key: cacheKey, maxAge: 600) {
            var reader = PostcardReader(cached)
            if let items = try? AidokuSettingItem
                .dynamicListDecoded(from: &reader) {
                return items
            }
        }
        do {
            return try await run { runner in
                let data = try runner.callExport("get_settings", args: [])
                AidokuDataCache.shared.write(data, key: cacheKey)
                var reader = PostcardReader(data)
                return try AidokuSettingItem.dynamicListDecoded(
                    from: &reader)
            }
        } catch {
            if let stale = AidokuDataCache.shared.readStale(
                Data.self, key: cacheKey) {
                var reader = PostcardReader(stale)
                if let items = try? AidokuSettingItem
                    .dynamicListDecoded(from: &reader) {
                    return items
                }
            }
            if Self.isUnimplementedExport("get_settings", error: error) {
                return nil
            }
            throw error
        }
    }

    /// listing 浏览（get_manga_list）：首页组件与 deep link
    /// 给出的 listing 走这里翻页。
    func mangaList(listing: AidokuListing, page: Int) async throws
        -> (entries: [AidokuManga], hasNextPage: Bool) {
        try await run { runner in
            let rid = runner.context.descriptors.put(
                .buffer(listing.postcardEncoded()))
            defer { runner.context.descriptors.remove(rid) }
            let data = try runner.callExport(
                "get_manga_list", args: [rid, Int32(page)])
            var reader = PostcardReader(data)
            let count = try reader.varint()
            guard count <= UInt64(reader.remaining) else {
                throw AidokuError.message("图源返回数据损坏（列表长度异常）")
            }
            var entries: [AidokuManga] = []
            entries.reserveCapacity(Int(count))
            for _ in 0..<count {
                entries.append(try AidokuManga.postcardDecoded(from: &reader))
            }
            let hasNext = try reader.boolean()
            return (entries, hasNext)
        }
    }

    /// deep link（handle_deep_link）：url 是 postcard String
    /// 描述符（宏里 read::<String>，不是裸 UTF-8）。
    /// 返回 nil = 源不处理这个链接；源没实现 trait 时
    /// 抛 unsupportedSource 让 UI 明说。
    func deepLink(url: String) async throws -> AidokuDeepLinkResult? {
        do {
            return try await run { runner in
                var writer = PostcardWriter()
                writer.string(url)
                let rid = runner.context.descriptors.put(
                    .buffer(writer.data))
                defer { runner.context.descriptors.remove(rid) }
                let data = try runner.callExport(
                    "handle_deep_link", args: [rid])
                var reader = PostcardReader(data)
                // 返回 Option<DeepLinkResult>：先 Option 标记，
                // 再三 Option 字段布局
                guard try reader.boolean() else { return nil }
                return try AidokuDeepLinkResult.postcardDecoded(
                    from: &reader)
            }
        } catch {
            if Self.isUnimplementedExport(
                "handle_deep_link", error: error) {
                throw AidokuError.unsupportedSource(
                    "这个图源未实现链接解析（handle_deep_link）")
            }
            throw error
        }
    }

    /// 设置变更通知（handle_notification）：fire-and-forget，
    /// 源没实现或处理失败只记日志，不打断设置写回。
    /// 参数同 deep link，是 postcard String 描述符；
    /// 宏成功返回 0，不走结果指针协议。
    func notify(_ notification: String) async {
        do {
            try await run { runner in
                var writer = PostcardWriter()
                writer.string(notification)
                let rid = runner.context.descriptors.put(
                    .buffer(writer.data))
                defer { runner.context.descriptors.remove(rid) }
                _ = try runner.callExportRaw(
                    "handle_notification", args: [rid])
            }
        } catch {
            AppLog.warn(.aidoku,
                        "[\(sourceID)] handle_notification(\(notification)) 失败：\(error.localizedDescription)")
        }
    }

    /// 把网页登录/CF 验证拿到的 cookie 回灌进本源 session，
    /// 后续 net 请求自动带上（UA 已统一，见 HostWebView）。
    func syncCookies(_ records: [AidokuCookieRecord]) {
        context.syncCookies(records)
    }

    /// 经源的 get_image_request 改写 URL/headers 后下载。
    /// 源没实现这个导出时退回直连（带站点 Referer）。
    func fetchImage(urlString: String,
                    context pageContext: [String: String]?) async throws -> Data {
        let cacheKey = urlString + "|" + (pageContext?.description ?? "")
        if let hit = imageCache.data(forKey: cacheKey) {
            return hit
        }
        let request = try await imageRequest(
            urlString: urlString, context: pageContext)
        let data = try await context.fetchData(request)
        imageCache.store(data, forKey: cacheKey)
        return data
    }

    /// 封面图片。P6 起与页面图一样先经 get_image_request
    /// 改写（aidoku-rs 规格：covers/thumbnails/pages 都走它），
    /// 源没实现时 imageRequest 内部退回直连+Referer，
    /// 与此前行为一致；下载仍走 fetchData 的 CF 兜底。
    func fetchCover(urlString: String) async throws -> Data {
        let cacheKey = "cover|" + urlString
        if let hit = imageCache.data(forKey: cacheKey) {
            return hit
        }
        let request = try await imageRequest(
            urlString: urlString, context: nil)
        let data = try await context.fetchData(request)
        imageCache.store(data, forKey: cacheKey)
        return data
    }

    private func imageRequest(urlString: String,
                              context pageContext: [String: String]?)
        async throws -> URLRequest {
        if imageRequestUnsupported {
            guard let url = URL(string: urlString) else {
                throw AidokuError.network("图片地址无效")
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            if let base = baseURLString {
                request.setValue(base, forHTTPHeaderField: "Referer")
            }
            return request
        }
        return try await run { runner in
            var writer = PostcardWriter()
            writer.string(urlString)
            let urlRID = runner.context.descriptors.put(.buffer(writer.data))
            defer { runner.context.descriptors.remove(urlRID) }

            var contextRID: Int32 = -1
            if let pageContext {
                // HashMap 编码按 key 排序，保证同一 context
                // 字节确定（字典遍历顺序不稳定）
                var mapWriter = PostcardWriter()
                mapWriter.varint(UInt64(pageContext.count))
                for key in pageContext.keys.sorted() {
                    mapWriter.string(key)
                    mapWriter.string(pageContext[key] ?? "")
                }
                contextRID = runner.context.descriptors.put(
                    .buffer(mapWriter.data))
            }
            defer {
                if contextRID >= 0 {
                    runner.context.descriptors.remove(contextRID)
                }
            }

            do {
                let data = try runner.callExport(
                    "get_image_request", args: [urlRID, contextRID])
                var reader = PostcardReader(data)
                let requestRID = Int32(try reader.zigzag())
                // 无效请求也要回收句柄，不然每次封面失败漏一个
                defer { runner.context.descriptors.remove(requestRID) }
                guard let hostRequest =
                        runner.context.descriptors.request(requestRID),
                      let rewritten = hostRequest.url,
                      let url = URL(string: rewritten) else {
                    throw AidokuError.message("图源返回的图片请求无效")
                }
                var request = URLRequest(url: url)
                request.httpMethod = hostRequest.method
                request.httpBody = hostRequest.body
                request.timeoutInterval = hostRequest.timeout ?? 30
                for (key, value) in hostRequest.headers {
                    // UA 与 Cookie 由宿主统一管：cf_clearance
                    // 绑宿主 UA，图片只带 cf_clearance 不带
                    // 登录 cookie（3.61/3.62 教训），源自设的
                    // 这两个头剥掉，其余（Referer 等）保留
                    let lowered = key.lowercased()
                    if lowered == "user-agent" || lowered == "cookie" {
                        continue
                    }
                    request.setValue(value, forHTTPHeaderField: key)
                }
                return request
            } catch {
                runner.imageRequestUnsupported = true
                // 源没实现 get_image_request（导出不存在）时直连兜底；
                // 其他错误也兜底一次，图片能出来比严格报错重要。
                AppLog.warn(.aidoku,
                            "[\(runner.sourceID)] get_image_request 失败，退回直连：\(error.localizedDescription)")
                guard let url = URL(string: urlString) else {
                    throw AidokuError.network("图片地址无效")
                }
                var request = URLRequest(url: url)
                request.timeoutInterval = 30
                if let base = runner.baseURLString {
                    request.setValue(base, forHTTPHeaderField: "Referer")
                }
                return request
            }
        }
    }

    // MARK: - 执行线程与 WASM 调用（以下只在 executor 线程上执行）

    private func run<T>(_ work: @escaping (AidokuSourceRunner) throws -> T)
        async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            executor.submit {
                do {
                    try self.ensureLoaded()
                    continuation.resume(returning: try work(self))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func ensureLoaded() throws {
        if wasm != nil { return }
        if let loadError { throw loadError }
        do {
            try load()
        } catch {
            loadError = error
            throw error
        }
    }

    private func load() throws {
        AppLog.breadcrumb(.aidoku, "[\(sourceID)] 开始加载图源 \(sourceName)")
        let data = try Data(contentsOf: wasmURL)
        AppLog.breadcrumb(.aidoku,
                          "[\(sourceID)] main.wasm 已读入（\(data.count) 字节）")
        guard data.count <= AidokuPackage.maxWasmBytes else {
            throw AidokuError.invalidPackage("main.wasm 超过大小上限")
        }
        // Wasm3 不拷贝字节码，指针必须在 runtime 存活期间一直有效，
        // 所以单独分配一块内存持有，deinit 时才释放。
        let bytes = UnsafeMutablePointer<UInt8>.allocate(
            capacity: max(data.count, 1))
        data.withUnsafeBytes { buffer in
            if let source = buffer.baseAddress {
                UnsafeMutableRawPointer(bytes).copyMemory(
                    from: source, byteCount: data.count)
            }
        }
        wasmBytes = bytes
        wasmByteCount = data.count

        var errBuf = [CChar](repeating: 0, count: 256)
        let hostPointer = Unmanaged.passUnretained(context).toOpaque()
        guard let created = aidoku_wasm_create(
            bytes, UInt32(data.count), 1024 * 1024,
            hostPointer, aidokuHostDispatch, &errBuf, UInt32(errBuf.count))
        else {
            throw AidokuError.wasmTrap(
                "创建 WASM runtime 失败：\(String(cString: errBuf))")
        }
        wasm = created
        AppLog.breadcrumb(.aidoku, "[\(sourceID)] WASM runtime 已创建")

        // 顺序：先 load 再 link import（这版 Wasm3 的要求，桥接层已实测）
        if aidoku_wasm_load(created, &errBuf, UInt32(errBuf.count)) != 0 {
            throw AidokuError.wasmTrap(
                "加载图源失败：\(String(cString: errBuf))")
        }
        AppLog.breadcrumb(.aidoku, "[\(sourceID)] 模块已实例化，开始 link import")
        var linked = 0
        var linkFailed: [String] = []
        for importID in AidokuImportID.all {
            // 源没用到的 import 注册会失败，忽略即可；真正缺失的
            // import 在调用时 trap 并报出名字。失败名单记进日志，
            // 签名对不上时一眼能看出来。
            if aidoku_wasm_link_import(
                created, importID.module, importID.name,
                importID.signature, importID.rawValue,
                &errBuf, UInt32(errBuf.count)) == 0 {
                linked += 1
            } else {
                linkFailed.append("\(importID.module).\(importID.name)")
            }
        }
        AppLog.breadcrumb(
            .aidoku,
            "[\(sourceID)] import link 完成：成功 \(linked)，失败 [\(linkFailed.joined(separator: ", "))]")
        // start() 初始化源实例（register_source 宏生成）
        _ = try callExportRaw("start", args: [])
        AppLog.breadcrumb(.aidoku, "[\(sourceID)] 图源已加载（\(sourceName)）")
    }

    /// 调导出函数并按结果指针协议读回 postcard 数据。
    private func callExport(_ name: String, args: [Int32]) throws -> Data {
        let ptr = try callExportRaw(name, args: args)
        guard ptr > 0 else {
            throw AidokuError.sourceError(
                "图源 \(name) 返回错误码 \(ptr)")
        }
        guard let wasm else {
            throw AidokuError.wasmTrap("runtime 未初始化")
        }
        var memSize: UInt32 = 0
        guard let memory = aidoku_wasm_memory(wasm, &memSize) else {
            throw AidokuError.wasmTrap("guest 内存不可用")
        }
        let guest = GuestMemory(base: UnsafeMutableRawPointer(memory),
                                size: Int(memSize))
        defer {
            // 读完（或出错）都要让 guest 释放结果缓冲
            _ = try? callExportRaw("free_result", args: [ptr])
        }
        guard let header = guest.read(ptr: ptr, length: 8) else {
            throw AidokuError.wasmTrap("结果指针越界")
        }
        let length = Self.readInt32LE(header, offset: 0)
        if length == -1 {
            guard let realHeader = guest.read(ptr: ptr + 8, length: 4)
            else {
                throw AidokuError.wasmTrap("错误结果指针越界")
            }
            let realLength = Self.readInt32LE(realHeader, offset: 0)
            let messageLength = max(Int(realLength) - 12, 0)
            let messageData = guest.read(
                ptr: ptr + 12, length: Int32(messageLength)) ?? Data()
            let message = String(decoding: messageData, as: UTF8.self)
            throw AidokuError.sourceError(
                message.isEmpty ? "图源返回未知错误" : message)
        }
        guard length > 8, length <= Int32(memSize) else {
            throw AidokuError.wasmTrap("结果长度异常（\(length)）")
        }
        guard let data = guest.read(ptr: ptr + 8, length: length - 8) else {
            throw AidokuError.wasmTrap("结果数据越界")
        }
        return data
    }

    private static func readInt32LE(_ data: Data, offset: Int) -> Int32 {
        let value = UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
        return Int32(bitPattern: value)
    }

    @discardableResult
    private func callExportRaw(_ name: String, args: [Int32]) throws -> Int32 {
        guard let wasm else {
            throw AidokuError.wasmTrap("runtime 未初始化")
        }
        var errBuf = [CChar](repeating: 0, count: 256)
        var outResult: Int32 = 0
        if name != "free_result" {
            AppLog.breadcrumb(.aidoku, "[\(sourceID)] 调用 \(name) 开始")
        }
        let rc = args.withUnsafeBufferPointer { buffer in
            aidoku_wasm_call(wasm, name, buffer.baseAddress,
                             Int32(args.count), &outResult,
                             &errBuf, UInt32(errBuf.count))
        }
        if rc != 0 {
            let message = String(cString: errBuf)
            AppLog.breadcrumb(.aidoku,
                              "[\(sourceID)] \(name) trap：\(message)")
            throw AidokuError.wasmTrap(message)
        }
        if name != "free_result" {
            AppLog.breadcrumb(
                .aidoku, "[\(sourceID)] 调用 \(name) 返回 \(outResult)")
        }
        return outResult
    }
}

// MARK: - WASM 执行线程
//
// 不用 GCD 队列：GCD 工作线程栈只有 512KB，Wasm3 解释器 + Rust
// guest 的原生调用链（编译期递归、serde 解析、host import 回调
// Swift）都压在这条栈上，真机 arm64 帧比 Linux x86_64 大，
// 512KB 有溢出风险（3.41 点进图源闪退的嫌疑之一）。专用线程
// 给 16MB 栈（虚拟内存，按需提交），串行执行 job。
final class AidokuWasmExecutor {
    private let condition = NSCondition()
    private var jobs: [() -> Void] = []
    private var stopped = false
    private var thread: Thread?

    init(name: String) {
        let thread = Thread { [weak self] in
            self?.runLoop()
        }
        thread.name = name
        thread.stackSize = 16 * 1024 * 1024
        thread.qualityOfService = .userInitiated
        self.thread = thread
        thread.start()
    }

    func submit(_ job: @escaping () -> Void) {
        condition.lock()
        if stopped {
            condition.unlock()
            job() // 已停机时就地执行，避免 continuation 永远不 resume
            return
        }
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }

    func shutdown() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }

    private func runLoop() {
        while true {
            condition.lock()
            while jobs.isEmpty && !stopped {
                condition.wait()
            }
            if stopped && jobs.isEmpty {
                condition.unlock()
                return
            }
            let job = jobs.removeFirst()
            condition.unlock()
            job()
        }
    }
}
