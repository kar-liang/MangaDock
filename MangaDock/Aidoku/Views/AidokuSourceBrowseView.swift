import SwiftUI
import UIKit

/// 源内浏览：分类网格 + 关键词搜索 + select 筛选器，滚到底自动翻页。
///
/// 分类和搜索走的是同一个 runner.search：query 为 nil 是分类浏览，
/// 非 nil 是关键词搜索；筛选器两种模式都带上（源自己决定用不用）。
struct AidokuSourceBrowseView: View {
    let source: InstalledAidokuSource

    /// runner 解析一次后缓存：每次 body 渲染都调 store.runner(for:)
    /// 可能反复新建 WASM 实例，封面加载也共用这一个。
    @State private var runner: AidokuSourceRunner?
    @State private var entries: [AidokuManga] = []
    @State private var page = 1
    @State private var hasNextPage = false
    @State private var isLoading = false
    @State private var isLoadingMore = false
    /// 首屏/刷新失败（整页错误态）和翻页失败（列表底部重试）分开，
    /// 翻页失败不该把已经加载的漫画全清掉。
    @State private var errorMessage: String?
    @State private var loadMoreError: String?
    @State private var query = ""
    /// 已提交的搜索词；nil = 分类浏览。输入中不实时搜 ——
    /// 每敲一个字就跑一次 WASM + 网络太浪费，提交后才搜。
    @State private var submittedQuery: String?
    /// select 筛选器当前选中项：filterID → options 下标，缺省 0（默认项）。
    @State private var selectedFilterIndex: [String: Int] = [:]
    /// 加载代次：快速切换筛选/搜索时旧请求回来要丢弃，
    /// 不然慢的那次会把新结果覆盖掉。
    @State private var loadToken = 0
    /// P6 deep link：粘贴链接解析后跳转目标
    @State private var showDeepLinkSheet = false
    @State private var deepLinkManga: AidokuManga?
    @State private var deepLinkListing: AidokuListing?

    /// 只做 select 类型筛选器（MVP 范围）；没有 options 的跳过。
    private var selectFilters: [AidokuStaticFilter] {
        source.filters.filter { filter in
            filter.type == "select" && !(filter.options?.isEmpty ?? true)
        }
    }

    /// 选中非默认项才传 FilterValue —— 默认项就是源的默认行为，
    /// 传过去反而可能让源走另一条分支。value 取 ids 对应项，
    /// ids 缺失/对不齐时退回用 options 原文（Aidoku 的惯例）。
    private var filterValues: [AidokuFilterValue] {
        selectFilters.compactMap { filter in
            let index = selectedFilterIndex[filter.filterID] ?? 0
            guard index > 0, let options = filter.options,
                  index < options.count else { return nil }
            let value: String
            if let ids = filter.ids, index < ids.count {
                value = ids[index]
            } else {
                value = options[index]
            }
            return .select(id: filter.filterID, value: value)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !selectFilters.isEmpty {
                filterBar
            }
            content
        }
        .navigationTitle(source.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 16) {
                    // P6 源首页（get_home）；没实现的源进去明说
                    NavigationLink {
                        AidokuSourceHomeView(source: source)
                    } label: {
                        Image(systemName: "house")
                    }
                    .accessibilityLabel("图源首页")
                    // P6 deep link：粘贴站内链接解析跳转
                    Button {
                        showDeepLinkSheet = true
                    } label: {
                        Image(systemName: "link")
                    }
                    .accessibilityLabel("解析链接")
                    // 设置入口常驻：动态设置（get_settings）的源
                    // 可能没有静态 settings.json
                    NavigationLink {
                        AidokuSourceSettingsView(source: source)
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("图源设置")
                }
            }
        }
        .sheet(isPresented: $showDeepLinkSheet) {
            AidokuDeepLinkSheet(source: source) { result in
                switch result {
                case .manga(let key):
                    deepLinkManga = AidokuManga(key: key, title: key)
                case .chapter(let mangaKey, _):
                    // 章节级跳转先落到漫画详情，章节 key
                    // 详情页刷新后由用户点选（见 P6 清单）
                    deepLinkManga = AidokuManga(key: mangaKey,
                                                title: mangaKey)
                case .listing(let listing):
                    deepLinkListing = listing
                }
            }
        }
        .navigationDestination(item: $deepLinkManga) { manga in
            AidokuMangaView(source: source, initialManga: manga)
                .hidesRootBar()
        }
        .navigationDestination(item: $deepLinkListing) { listing in
            AidokuListingView(source: source, listing: listing)
        }
        // 搜索框常驻显示：默认 drawer 要下拉才出现，真机上根本找不到
        .searchable(text: $query,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "搜漫画")
        .onSubmit(of: .search) {
            let keyword = query.trimmingCharacters(in: .whitespaces)
            submittedQuery = keyword.isEmpty ? nil : keyword
            Task { await reload() }
        }
        .onChange(of: query) { _, newValue in
            // 清空搜索框 = 回到分类浏览，不用再点一次提交
            if newValue.trimmingCharacters(in: .whitespaces).isEmpty,
               submittedQuery != nil {
                submittedQuery = nil
                Task { await reload() }
            }
        }
        .task {
            AppLog.breadcrumb(.aidoku, "进入图源浏览页 \(source.name)（\(source.id)）")
            // 只在首次出现时加载；从详情页返回不要把列表和滚动位置刷掉
            if entries.isEmpty && !isLoading && errorMessage == nil {
                await reload()
            }
        }
    }

    // MARK: - 筛选器

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                // 用 filterID 做身份：filter.id 本身可空，
                // 多个空 id 的筛选器会撞 ForEach 的 id
                ForEach(selectFilters, id: \.filterID) { filter in
                    filterMenu(filter)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func filterMenu(_ filter: AidokuStaticFilter) -> some View {
        let options = filter.options ?? []
        let selected = selectedFilterIndex[filter.filterID] ?? 0
        let currentTitle = selected < options.count ? options[selected] : filter.title
        return Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                Button {
                    guard selectedFilterIndex[filter.filterID] != index else { return }
                    selectedFilterIndex[filter.filterID] = index
                    Task { await reload() }
                } label: {
                    if index == selected {
                        Label(option, systemImage: "checkmark")
                    } else {
                        Text(option)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text("\(filter.title)：\(currentTitle)")
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(Color.secondary.opacity(0.12), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        if isLoading && entries.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text(submittedQuery == nil ? "正在加载分类…" : "正在搜索…")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage, entries.isEmpty {
            ErrorStateView(message: errorMessage) {
                Task { await reload() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if entries.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "tray")
                    .font(.system(size: 36, weight: .light))
                    .foregroundColor(.secondary)
                Text(submittedQuery == nil
                     ? "这个分类下没有漫画。"
                     : "没有搜到「\(submittedQuery ?? "")」。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            grid
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: LibraryGrid.columns, spacing: 16) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, manga in
                    NavigationLink {
                        AidokuMangaView(source: source, initialManga: manga)
                            .hidesRootBar()
                    } label: {
                        mangaCell(manga)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        // 最后一项出现 = 滚到底，顺手拉下一页；
                        // hasNextPage 和加载中标记防重复触发
                        if index == entries.count - 1 {
                            loadNextPageIfNeeded()
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            footer
        }
        .refreshable {
            await reload(forceRefresh: true)
        }
    }

    @ViewBuilder
    private var footer: some View {
        if isLoadingMore {
            HStack(spacing: 10) {
                ProgressView()
                Text("正在加载下一页…")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.bottom, 12)
        } else if let loadMoreError {
            VStack(spacing: 8) {
                Text(loadMoreError)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                Button("重试加载下一页") {
                    loadNextPageIfNeeded(force: true)
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 12)
        } else if !hasNextPage && !entries.isEmpty {
            Text("已经到底了")
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.bottom, 12)
        }
    }

    private func mangaCell(_ manga: AidokuManga) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            AsyncCoverView(runner: runner, cover: manga.cover, title: manga.title)
            Text(manga.title)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundColor(.primary)
                // 固定两行高，同一行格子的封面才对齐
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .topLeading)
        }
        // 整格可点：标题右侧空白不补命中形状会点不动
        .contentShape(Rectangle())
    }

    // MARK: - 加载

    @MainActor
    private func reload(forceRefresh: Bool = false) async {
        await fetchPage(1, replacing: true, forceRefresh: forceRefresh)
    }

    private func loadNextPageIfNeeded(force: Bool = false) {
        guard hasNextPage, !isLoading, !isLoadingMore else { return }
        // 翻页失败后 onAppear 还会反复触发，默认不自动重试，
        // 等用户点底部的重试按钮（force）再拉
        guard force || loadMoreError == nil else { return }
        let nextPage = page + 1
        Task { await fetchPage(nextPage, replacing: false) }
    }

    @MainActor
    private func fetchPage(_ targetPage: Int, replacing: Bool,
                           forceRefresh: Bool = false) async {
        guard let runner = resolveRunner() else { return }
        loadToken += 1
        let token = loadToken
        if replacing {
            isLoading = true
        } else {
            isLoadingMore = true
        }
        loadMoreError = nil
        do {
            let result = try await runner.search(query: submittedQuery,
                                                 page: targetPage,
                                                 filters: filterValues,
                                                 forceRefresh: forceRefresh)
            // 期间又发起了新加载（切筛选/搜索），这次结果作废
            guard token == loadToken else { return }
            if replacing {
                entries = result.entries
            } else {
                // 源翻页偶尔会重复给上一页的条目，按 key 去重，
                // 不然 ForEach 的 id 重复会渲染错乱
                let known = Set(entries.map(\.id))
                entries += result.entries.filter { !known.contains($0.id) }
            }
            page = targetPage
            hasNextPage = result.hasNextPage
            errorMessage = nil
        } catch {
            guard token == loadToken else { return }
            if replacing {
                entries = []
                hasNextPage = false
                errorMessage = error.localizedDescription
            } else {
                loadMoreError = error.localizedDescription
            }
        }
        if token == loadToken {
            isLoading = false
            isLoadingMore = false
        }
    }

    /// 解析 runner（失败把错误放进整页错误态，可重试）。
    /// store 是 @MainActor，调用方都在主线程上下文里。
    @MainActor
    private func resolveRunner() -> AidokuSourceRunner? {
        if let runner { return runner }
        do {
            let resolved = try AidokuSourceStore.shared.runner(for: source.id)
            runner = resolved
            return resolved
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

// MARK: - 封面图

/// 经源的 fetchCover 加载封面（带 Referer、走 runner 的内存缓存）。
///
/// 调用方必须给宽度（网格列宽或固定 frame），高度按 2:3 封面比例推导，
/// 和书架 CoverBox 一致。runner 为 nil（源已卸载等）时只显示占位图。
struct AsyncCoverView: View {
    let runner: AidokuSourceRunner?
    let cover: String?
    /// 封面加载失败时按标题去 Bangumi 找封面兜底。
    var title: String? = nil

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Color.clear
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    placeholder
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            // cover 变了（cell 复用）就重载；旧任务会被系统取消，
            // load 里再查一次 isCancelled 防迟到的旧图盖掉新图
            .task(id: cover ?? "") {
                await load()
            }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.24), Color(white: 0.13)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: failed ? "photo.badge.exclamationmark" : "photo")
                .font(.system(size: 22, weight: .light))
                .foregroundColor(.white.opacity(0.55))
        }
    }

    private func load() async {
        image = nil
        failed = false
        if let runner, let cover, !cover.isEmpty {
            do {
                let data = try await runner.fetchCover(urlString: cover)
                guard !Task.isCancelled else { return }
                if let decoded = UIImage(data: data) {
                    image = decoded
                    return
                }
            } catch {
                if Task.isCancelled { return }
            }
        }
        // 源封面没加载出来：Bangumi 按标题兜底（同样走磁盘缓存）
        if let title,
           let entry = await BangumiCover.shared.entry(title: title),
           let coverURL = entry.cover {
            let cacheKey = "cover|" + coverURL
            var data = AidokuImageCache.shared.data(forKey: cacheKey)
            if data == nil, let url = URL(string: coverURL),
               let (fetched, _) = try? await URLSession.shared.data(
                   from: url) {
                AidokuImageCache.shared.store(fetched, forKey: cacheKey)
                data = fetched
            }
            if let data, !Task.isCancelled,
               let decoded = UIImage(data: data) {
                image = decoded
                return
            }
        }
        if !Task.isCancelled {
            failed = true
        }
    }
}

// MARK: - P6：deep link 解析

/// 粘贴站内链接，经源 handle_deep_link 解析后回调跳转。
/// 源没实现或不处理这个链接时明说，不假装跳转。
private struct AidokuDeepLinkSheet: View {
    let source: InstalledAidokuSource
    var onResolve: (AidokuDeepLinkResult) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var isResolving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("粘贴\(source.name)的站内链接",
                              text: $urlText)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } footer: {
                    if let errorMessage {
                        Text(errorMessage)
                            .foregroundColor(.red)
                    }
                }
                Section {
                    Button {
                        Task { await resolve() }
                    } label: {
                        HStack {
                            Text("解析并打开")
                            if isResolving {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isResolving
                              || urlText.trimmingCharacters(
                                in: .whitespaces).isEmpty)
                }
            }
            .navigationTitle("解析链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    @MainActor
    private func resolve() async {
        let url = urlText.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return }
        isResolving = true
        errorMessage = nil
        do {
            let runner = try AidokuSourceStore.shared
                .runner(for: source.id)
            if let result = try await runner.deepLink(url: url) {
                dismiss()
                onResolve(result)
            } else {
                errorMessage = "这个图源不处理这个链接。"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isResolving = false
    }
}
