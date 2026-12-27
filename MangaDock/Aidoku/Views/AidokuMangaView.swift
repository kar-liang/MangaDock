import SwiftUI
import UIKit

/// 漫画详情：封面/作者/状态/标签/简介 + 加入书架 + 章节列表。
///
/// 进页面先用 initialManga（列表页/书架传来的占位）把头部画出来，
/// 再 mangaUpdate 拉详情和章节合并 —— 网络慢时页面也不是一片空白。
struct AidokuMangaView: View {
    let source: InstalledAidokuSource
    let initialManga: AidokuManga

    @ObservedObject private var store = AidokuSourceStore.shared

    @State private var manga: AidokuManga
    @State private var runner: AidokuSourceRunner?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var didLoad = false
    /// false = 源顺序展示（Aidoku 源惯例是最新话在前），
    /// true = 反过来正序。只影响列表展示，阅读顺序不受影响。
    @State private var sortAscending = false
    @State private var readerTarget: AidokuReaderTarget?

    init(source: InstalledAidokuSource, initialManga: AidokuManga) {
        self.source = source
        self.initialManga = initialManga
        _manga = State(initialValue: initialManga)
    }

    /// 源给的章节顺序（惯例最新在前）。
    private var sourceChapters: [AidokuChapter] {
        manga.chapters ?? []
    }

    private var displayedChapters: [AidokuChapter] {
        sortAscending ? Array(sourceChapters.reversed()) : sourceChapters
    }

    /// 阅读顺序固定为最早→最新，这样阅读页的「上一章/下一章」
    /// 语义不随列表排序切换而翻转。
    private var readingChapters: [AidokuChapter] {
        Array(sourceChapters.reversed())
    }

    private var progressEntry: AidokuShelfEntry? {
        store.progress(sourceID: source.id, mangaKey: manga.key)
    }

    /// 续读目标章节：进度里存的 chapterKey 还能在章节列表里找到才给按钮，
    /// 源改版导致 key 对不上时宁可不显示，也别跳到错误章节。
    private var continueChapter: AidokuChapter? {
        guard let chapterKey = progressEntry?.chapterKey else { return nil }
        return sourceChapters.first { $0.key == chapterKey }
    }

    var body: some View {
        List {
            headerSection
            actionSection
            if let description = manga.description, !description.isEmpty {
                Section("简介") {
                    Text(description)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            chaptersSection
        }
        .navigationTitle(manga.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // 只拉一次：从阅读页回来不要把章节列表刷掉重拉，
            // 进度高亮靠 store 的 @Published 自动更新
            guard !didLoad else { return }
            didLoad = true
            await load()
        }
        .fullScreenCover(item: $readerTarget) { target in
            if let runner {
                AidokuReaderView(source: source,
                                 manga: manga,
                                 chapters: readingChapters,
                                 startIndex: target.index,
                                 startPage: target.startPage,
                                 runner: runner)
            } else {
                // 章节都加载出来了 runner 必然在，这里只是兜底不留空白页
                readerUnavailable
            }
        }
    }

    private var readerUnavailable: some View {
        VStack(spacing: 14) {
            Text("图源未就绪，请返回重试。")
                .font(.footnote)
                .foregroundColor(.secondary)
            Button("关闭") { readerTarget = nil }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 头部

    private var headerSection: some View {
        Section {
            HStack(alignment: .top, spacing: 14) {
                AsyncCoverView(runner: runner, cover: manga.cover)
                    .frame(width: 110)
                VStack(alignment: .leading, spacing: 6) {
                    Text(manga.title)
                        .font(.headline)
                    if let authors = joinedNames(manga.authors) {
                        Text("作者：\(authors)")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    if let artists = joinedNames(manga.artists) {
                        Text("画师：\(artists)")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    HStack(spacing: 8) {
                        if let statusText = manga.statusText {
                            Text(statusText)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                .foregroundColor(.accentColor)
                        }
                        Text(source.name)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .listRowSeparator(.hidden)

            if let tags = manga.tags, !tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        // 标签可能重复，用下标做身份免得撞 id
                        ForEach(Array(tags.enumerated()), id: \.offset) { _, tag in
                            Text(tag)
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 32)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                }
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
            }
        }
    }

    private func joinedNames(_ names: [String]?) -> String? {
        let cleaned = (names ?? []).filter { !$0.isEmpty }
        return cleaned.isEmpty ? nil : cleaned.joined(separator: "、")
    }

    // MARK: - 操作按钮

    private var actionSection: some View {
        Section {
            HStack(spacing: 12) {
                shelfButton
                if let continueChapter {
                    Button {
                        openReader(chapter: continueChapter,
                                   startPage: progressEntry?.page ?? 0)
                    } label: {
                        Label("继续阅读 \(continueChapter.displayTitle)",
                              systemImage: "play.fill")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .listRowSeparator(.hidden)
        }
    }

    @ViewBuilder
    private var shelfButton: some View {
        let onShelf = store.isOnShelf(sourceID: source.id, mangaKey: manga.key)
        // 有续读按钮时书架按钮降为次要样式，视觉重心给续读
        if continueChapter == nil {
            Button {
                store.toggleShelf(sourceID: source.id, manga: manga)
            } label: {
                shelfButtonLabel(onShelf: onShelf)
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button {
                store.toggleShelf(sourceID: source.id, manga: manga)
            } label: {
                shelfButtonLabel(onShelf: onShelf)
            }
            .buttonStyle(.bordered)
        }
    }

    private func shelfButtonLabel(onShelf: Bool) -> some View {
        Label(onShelf ? "移出书架" : "加入书架",
              systemImage: onShelf ? "bookmark.fill" : "bookmark")
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
    }

    // MARK: - 章节列表

    private var chaptersSection: some View {
        Section {
            if isLoading && sourceChapters.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在加载详情和章节…")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .frame(minHeight: 44)
            } else if let errorMessage, sourceChapters.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { await load() }
                }
                .listRowSeparator(.hidden)
            } else if sourceChapters.isEmpty {
                Text("这个源没有返回章节。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .frame(minHeight: 44)
            } else {
                ForEach(displayedChapters) { chapter in
                    Button {
                        openReader(chapter: chapter, startPage: 0)
                    } label: {
                        chapterRow(chapter)
                    }
                    .buttonStyle(.plain)
                    // 行内边距收窄，让按钮命中区尽量铺满整行
                    .listRowInsets(EdgeInsets(top: 2, leading: 16,
                                              bottom: 2, trailing: 16))
                }
            }
        } header: {
            HStack {
                Text("章节（\(sourceChapters.count)）")
                Spacer()
                Button {
                    sortAscending.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text(sortAscending ? "正序" : "倒序")
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.caption2)
                    }
                    .font(.footnote)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(sortAscending ? "当前正序，点按切换为倒序"
                                                  : "当前倒序，点按切换为正序")
            }
        }
    }

    private func chapterRow(_ chapter: AidokuChapter) -> some View {
        let isProgressChapter = progressEntry?.chapterKey == chapter.key
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(chapter.displayTitle)
                    .lineLimit(1)
                    .foregroundColor(isProgressChapter ? .accentColor : .primary)
                if let dateText = chapterDateText(chapter) {
                    Text(dateText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 8)
            if chapter.locked {
                Label("锁定", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundColor(.orange)
            }
            if isProgressChapter, let progressEntry {
                Label("读到第\(progressEntry.page + 1)页",
                      systemImage: "bookmark.fill")
                    .font(.caption)
                    .foregroundColor(.accentColor)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary.opacity(0.6))
        }
        .frame(minHeight: 48)
        // 整行可点，不只是标题文字那一小块
        .contentShape(Rectangle())
    }

    private func chapterDateText(_ chapter: AidokuChapter) -> String? {
        guard let timestamp = chapter.dateUploaded, timestamp > 0 else { return nil }
        // Aidoku 约定是秒级 Unix 时间；个别源会给毫秒，大到离谱就按毫秒折算
        let seconds = timestamp > 10_000_000_000
            ? TimeInterval(timestamp) / 1000
            : TimeInterval(timestamp)
        return Date(timeIntervalSince1970: seconds)
            .formatted(date: .abbreviated, time: .omitted)
    }

    // MARK: - 加载 / 打开阅读页

    @MainActor
    private func load() async {
        guard let runner = resolveRunner() else { return }
        isLoading = true
        errorMessage = nil
        do {
            let updated = try await runner.mangaUpdate(manga,
                                                       needsDetails: true,
                                                       needsChapters: true)
            manga = merged(initial: manga, updated: updated)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    /// 详情合并：源返回的空字段不覆盖已有值。
    /// 有的源详情选择器对不上站点标签，title/作者/简介会整片回来空的
    /// （探针实测），直接替换的话标题当场变空白。
    private func merged(initial: AidokuManga, updated: AidokuManga) -> AidokuManga {
        var result = updated
        // key 以进来时为准：书架和进度都按这个 key 存，
        // 源详情里 key 写法不同也不能换掉
        result.key = initial.key
        if result.title.isEmpty { result.title = initial.title }
        if (result.cover ?? "").isEmpty { result.cover = initial.cover }
        if (result.authors ?? []).allSatisfy({ $0.isEmpty }) {
            result.authors = initial.authors
        }
        if (result.artists ?? []).allSatisfy({ $0.isEmpty }) {
            result.artists = initial.artists
        }
        if (result.description ?? "").isEmpty {
            result.description = initial.description
        }
        if (result.url ?? "").isEmpty { result.url = initial.url }
        if (result.tags ?? []).isEmpty { result.tags = initial.tags }
        if result.status == 0 { result.status = initial.status }
        if result.chapters == nil { result.chapters = initial.chapters }
        return result
    }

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

    private func openReader(chapter: AidokuChapter, startPage: Int) {
        guard let index = readingChapters.firstIndex(where: { $0.key == chapter.key })
        else { return }
        readerTarget = AidokuReaderTarget(index: index, startPage: startPage)
    }
}

/// 阅读页的呈现目标：阅读顺序里的章节下标 + 起始页（续读用）。
private struct AidokuReaderTarget: Identifiable {
    let index: Int
    let startPage: Int
    var id: Int { index }
}

// MARK: - 阅读页

/// 纵向滚动条漫式阅读页：逐页经 runner.fetchImage 加载
/// （源的 get_image_request 改写在 runner 内部完成）。
///
/// chapters 传入的是阅读顺序（最早→最新），上一章/下一章
/// 就是下标 -1/+1，切换时重新拉 pageList。
struct AidokuReaderView: View {
    let source: InstalledAidokuSource
    let manga: AidokuManga
    let chapters: [AidokuChapter]
    let startIndex: Int
    let startPage: Int
    let runner: AidokuSourceRunner

    @Environment(\.dismiss) private var dismiss
    // 不用 @ObservedObject：recordProgress 会发布 shelf 变化，
    // 观察它会让阅读页每翻一页就整页重渲染
    private let store = AidokuSourceStore.shared

    @State private var currentIndex: Int
    @State private var pages: [AidokuPage] = []
    @State private var currentPage: Int
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showBars = true
    @State private var didInitialLoad = false
    /// 续读恢复滚动位置完成前不记录进度 —— 否则首屏几页的
    /// onAppear 会先把进度写回第 0 页，恢复动作反而把进度弄丢
    @State private var didRestoreScroll: Bool
    /// 章节切换代次：快速连点上一章/下一章时旧请求回来要丢弃
    @State private var loadToken = 0

    init(source: InstalledAidokuSource, manga: AidokuManga,
         chapters: [AidokuChapter], startIndex: Int, startPage: Int,
         runner: AidokuSourceRunner) {
        self.source = source
        self.manga = manga
        self.chapters = chapters
        self.startIndex = startIndex
        self.startPage = startPage
        self.runner = runner
        _currentIndex = State(initialValue: min(max(startIndex, 0),
                                                max(chapters.count - 1, 0)))
        _currentPage = State(initialValue: max(startPage, 0))
        _didRestoreScroll = State(initialValue: startPage <= 0)
    }

    private var currentChapter: AidokuChapter? {
        chapters.indices.contains(currentIndex) ? chapters[currentIndex] : nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            content

            if showBars {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    if !pages.isEmpty {
                        bottomBar
                    }
                }
                .transition(.opacity)
            }
        }
        .preferredColorScheme(.dark)
        .task {
            guard !didInitialLoad else { return }
            didInitialLoad = true
            await loadChapter(index: currentIndex, startPage: startPage)
        }
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        if isLoading && pages.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                    .tint(.white)
                Text("正在加载页面…")
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.75))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage, pages.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundColor(.orange)
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Button("重试") {
                    Task { await loadChapter(index: currentIndex, startPage: 0) }
                }
                .buttonStyle(.borderedProminent)
                .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if pages.isEmpty {
            VStack(spacing: 14) {
                Text("这一章没有页面。")
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.75))
                Button("重试") {
                    Task { await loadChapter(index: currentIndex, startPage: 0) }
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            pageScrollView
        }
    }

    private var pageScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // 条漫切片无缝拼接，不要留缝隙
                LazyVStack(spacing: 0) {
                    ForEach(Array(pages.enumerated()), id: \.offset) { index, page in
                        pageView(page)
                            .id(index)
                            .frame(maxWidth: .infinity)
                            .onAppear {
                                pageAppeared(index)
                            }
                    }
                    chapterFooter
                }
            }
            // 章节切换换一个 ScrollView 身份，滚动位置自然回顶；
            // 续读再由 onAppear 跳到上次的页
            .id(currentIndex)
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showBars.toggle()
                }
            }
            .onAppear {
                if !didRestoreScroll {
                    proxy.scrollTo(currentPage, anchor: .top)
                    didRestoreScroll = true
                }
            }
        }
    }

    @ViewBuilder
    private func pageView(_ page: AidokuPage) -> some View {
        switch page.content {
        case .url(let urlString, let context):
            AidokuPageImageView(runner: runner,
                                urlString: urlString,
                                context: context)
        case .text(let text):
            Text(text)
                .font(.body)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        case .image:
            unsupportedPage(text: "这一页是图源内嵌图片，暂不支持显示。")
        case .zip:
            unsupportedPage(text: "这一页在 zip 包里，暂不支持显示。")
        }
    }

    private func unsupportedPage(text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.title3)
            Text(text)
                .font(.caption)
                .multilineTextAlignment(.center)
        }
        .foregroundColor(.white.opacity(0.5))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .padding(.horizontal, 32)
    }

    /// 章末的下一章入口：读完顺手就能接着看，不用先唤出底栏。
    @ViewBuilder
    private var chapterFooter: some View {
        if currentIndex + 1 < chapters.count {
            Button {
                switchChapter(to: currentIndex + 1)
            } label: {
                Label("下一章：\(chapters[currentIndex + 1].displayTitle)",
                      systemImage: "arrow.right.circle")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
        } else {
            Text("已经是最后一章了")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.5))
                .frame(maxWidth: .infinity, minHeight: 52)
                .padding(.vertical, 20)
        }
    }

    // MARK: - 顶栏 / 底栏

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("关闭阅读页")

            Text(currentChapter?.displayTitle ?? manga.title)
                .font(.footnote.weight(.medium))
                .foregroundColor(.white)
                .lineLimit(1)

            Spacer(minLength: 8)

            if !pages.isEmpty {
                Text("\(currentPage + 1)/\(pages.count)")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundColor(.white.opacity(0.85))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.75), Color.clear],
                           startPoint: .top, endPoint: .bottom)
        )
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            chapterSwitchButton(title: "上一章",
                                systemImage: "chevron.left",
                                targetIndex: currentIndex - 1)
            Spacer()
            chapterSwitchButton(title: "下一章",
                                systemImage: "chevron.right",
                                targetIndex: currentIndex + 1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // 复用阅读器悬浮工具条的玻璃面板，和其他阅读页一致
        .glassPanel(cornerRadius: 16)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func chapterSwitchButton(title: String, systemImage: String,
                                     targetIndex: Int) -> some View {
        let enabled = chapters.indices.contains(targetIndex) && !isLoading
        return Button {
            switchChapter(to: targetIndex)
        } label: {
            Label(title, systemImage: systemImage)
                .font(.footnote.weight(.medium))
                .foregroundColor(.white)
                .frame(minWidth: 96, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    // MARK: - 加载 / 进度

    private func switchChapter(to index: Int) {
        guard chapters.indices.contains(index), index != currentIndex else { return }
        // 切章从第一页看起，进度恢复只用于进阅读页那一次
        didRestoreScroll = true
        Task { await loadChapter(index: index, startPage: 0) }
    }

    @MainActor
    private func loadChapter(index: Int, startPage: Int) async {
        guard chapters.indices.contains(index) else {
            errorMessage = "章节不存在。"
            return
        }
        loadToken += 1
        let token = loadToken
        currentIndex = index
        currentPage = max(startPage, 0)
        isLoading = true
        errorMessage = nil
        pages = []
        do {
            let fetched = try await runner.pageList(manga: manga,
                                                    chapter: chapters[index])
            guard token == loadToken else { return }
            pages = fetched
            if currentPage >= fetched.count {
                currentPage = max(fetched.count - 1, 0)
            }
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
        }
        if token == loadToken {
            isLoading = false
        }
    }

    private func pageAppeared(_ index: Int) {
        // 续读恢复滚动前先不记，免得把已存进度冲掉（见 didRestoreScroll）
        guard didRestoreScroll, let chapter = currentChapter else { return }
        currentPage = index
        // store 内部节流写盘，这里只管报当前可见页
        store.recordProgress(sourceID: source.id,
                             manga: manga,
                             chapter: chapter,
                             page: index)
    }
}

// MARK: - 阅读页单页图

/// 一页漫画图：先按 0.7 估算比例占位（避免滚动时高度乱跳），
/// 加载后换成图片真实比例。经 runner.fetchImage 下载，
/// 源的 get_image_request 改写和 context 都在 runner 里处理。
private struct AidokuPageImageView: View {
    let runner: AidokuSourceRunner
    let urlString: String
    let context: [String: String]?

    @State private var image: UIImage?
    @State private var failed = false
    @State private var aspect: CGFloat?
    /// 失败点按重试：计数进 task id，变了就重新加载
    @State private var retryCount = 0

    var body: some View {
        ZStack {
            Color.black
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else if failed {
                Button {
                    retryCount += 1
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.title3)
                        Text("这张图加载失败，点按重试")
                            .font(.caption2)
                    }
                    .foregroundColor(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, minHeight: 160)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                ProgressView()
                    .tint(.white.opacity(0.7))
            }
        }
        .aspectRatio(aspect ?? 0.7, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipped()
        // url 变了（切章后 cell 复用）或点按重试都重新加载
        .task(id: "\(urlString)#\(retryCount)") {
            await load()
        }
    }

    private func load() async {
        image = nil
        failed = false
        aspect = nil
        do {
            let data = try await runner.fetchImage(urlString: urlString,
                                                   context: context)
            guard !Task.isCancelled else { return }
            if let decoded = UIImage(data: data) {
                image = decoded
                if decoded.size.height > 0 {
                    aspect = decoded.size.width / decoded.size.height
                }
            } else {
                failed = true
            }
        } catch {
            if !Task.isCancelled {
                failed = true
            }
        }
    }
}
