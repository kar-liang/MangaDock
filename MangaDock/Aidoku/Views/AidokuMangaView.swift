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
    @ObservedObject private var downloads = AidokuDownloadStore.shared

    @State private var manga: AidokuManga
    @State private var runner: AidokuSourceRunner?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var didLoad = false
    // Bangumi 元数据：与 WebDAV 详情页同一套（卡片+角色+手动关联）
    @State private var bangumi: BangumiSubject?
    @State private var bangumiCharacters: [BangumiCharacter] = []
    @State private var bangumiLoading = false
    @State private var bangumiTried = false
    @State private var showBangumiPicker = false
    @State private var summaryExpanded = false

    /// Bangumi 关联键：借用 WebDAV 的 seriesURL 槽位，图源用伪 URL 区分。
    private var bangumiKey: String { "aidoku://\(source.id)/\(manga.key)" }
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
            bangumiSection
            charactersSection
            chaptersSection
        }
        .refreshable { await load() }
        .navigationTitle(manga.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // 只拉一次：从阅读页回来不要把章节列表刷掉重拉，
            // 进度高亮靠 store 的 @Published 自动更新
            guard !didLoad else { return }
            didLoad = true
            await load()
        }
        .task { await loadBangumi() }
        .sheet(isPresented: $showBangumiPicker) {
            BangumiLinkView(seriesName: manga.title) { picked in
                BangumiClient.shared.link(seriesURL: bangumiKey,
                                          subjectID: picked.id)
                bangumi = picked
                bangumiTried = true
                bangumiCharacters = []
                Task {
                    // 搜索结果没有简介/评分，补拉详情再合并显示
                    if let full = await BangumiClient.shared
                        .detail(id: picked.id) {
                        bangumi = full
                    }
                    bangumiCharacters = await BangumiClient.shared
                        .characters(subjectID: picked.id)
                }
            }
        }
        .fullScreenCover(item: $readerTarget) { target in
            if let runner {
                AidokuLegacyReaderView(source: source,
                                       manga: manga,
                                       chapters: readingChapters,
                                       startIndex: target.index,
                                       startPage: target.startPage,
                                       runner: runner,
                                       store: store)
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
                AsyncCoverView(runner: runner, cover: manga.cover, title: manga.title)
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
                    if let bangumi {
                        HStack(spacing: 8) {
                            if let score = bangumi.rating?.score,
                               score > 0 {
                                HStack(spacing: 3) {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 11))
                                        .foregroundColor(.orange)
                                    Text(String(format: "%.1f", score))
                                        .font(.subheadline.weight(.bold))
                                        .foregroundColor(.orange)
                                }
                            }
                            if let total = bangumi.rating?.total,
                               total > 0 {
                                Text("\(total) 人评分")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            if let date = bangumi.date, !date.isEmpty {
                                Text(date)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        if joinedNames(manga.authors) == nil,
                           let authors = bangumi.authors {
                            Text("作者：\(authors)")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        if let publisher = bangumi.publisher {
                            Text(publisher)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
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

            if let summary = mergedSummary {
                Text(summary)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineSpacing(2)
                    .lineLimit(summaryExpanded ? nil : 3)
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            summaryExpanded.toggle()
                        }
                    }
                    .listRowSeparator(.hidden)
            }
        } footer: {
            if bangumi != nil {
                HStack {
                    Text("元数据来自 Bangumi")
                    Spacer()
                    Button("更换") { showBangumiPicker = true }
                        .font(.footnote)
                }
            }
        }
    }

    /// 简介合并：源简介优先，没有用 Bangumi 的。
    private var mergedSummary: String? {
        if let description = manga.description, !description.isEmpty {
            return description
        }
        if let summary = bangumi?.summary, !summary.isEmpty {
            return summary
        }
        return nil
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
        // 已在书架就不显示移出按钮（书架页长按可移除，Yuan 定）
        if onShelf {
            EmptyView()
        } else if continueChapter == nil {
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

    /// 章节列表上方的 Bangumi 卡片，与 WebDAV 详情页同一套。
    /// 匹配不到就降级成手动关联入口，不挡阅读。
    @ViewBuilder
    private var bangumiSection: some View {
        // 有数据时已合并进头部，这里只剩加载中/手动关联两种状态
        if bangumi != nil {
            EmptyView()
        } else if bangumiLoading {
            Section {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在匹配 Bangumi…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } else if bangumiTried && BangumiClient.shared.isEnabled {
            Section {
                Button {
                    showBangumiPicker = true
                } label: {
                    Label("关联 Bangumi 条目", systemImage: "link")
                }
            } footer: {
                Text("没自动对上这本书。可以手动搜一下，不关联也不影响阅读。")
            }
        }
    }

    @ViewBuilder
    private var charactersSection: some View {
        if !bangumiCharacters.isEmpty {
            Section {
                BangumiCharactersRow(characters: bangumiCharacters)
                    .listRowInsets(EdgeInsets())
            } header: {
                Text("角色（\(bangumiCharacters.count)）")
            }
        }
    }

    private func loadBangumi() async {
        guard BangumiClient.shared.isEnabled, !bangumiTried else { return }
        if let cached = BangumiClient.shared
            .cachedSubject(forSeriesURL: bangumiKey) {
            bangumi = cached
            bangumiTried = true
            if (cached.summary ?? "").isEmpty {
                Task {
                    if let full = await BangumiClient.shared
                        .detail(id: cached.id) {
                        bangumi = full
                    }
                }
            }
            if let chars = BangumiClient.shared
                .cachedCharacters(subjectID: cached.id) {
                bangumiCharacters = chars
            } else {
                Task {
                    bangumiCharacters = await BangumiClient.shared
                        .characters(subjectID: cached.id)
                }
            }
            return
        }
        if BangumiClient.shared.shouldSkipForNow() {
            bangumiTried = true
            return
        }
        bangumiLoading = true
        bangumi = await BangumiClient.shared.subject(
            forSeriesNamed: manga.title, seriesURL: bangumiKey)
        bangumiLoading = false
        bangumiTried = true
        if let subject = bangumi {
            bangumiCharacters = await BangumiClient.shared
                .characters(subjectID: subject.id)
        }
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
                    .contextMenu {
                        if downloads.isDownloaded(
                            sourceID: source.id, mangaKey: manga.key,
                            chapterKey: chapter.key) {
                            Button(role: .destructive) {
                                downloads.delete(
                                    sourceID: source.id,
                                    mangaKey: manga.key,
                                    chapterKey: chapter.key)
                            } label: {
                                Label("删除下载",
                                      systemImage: "trash")
                            }
                        } else {
                            Button {
                                Task { await downloadChapter(chapter) }
                            } label: {
                                Label("下载本章",
                                      systemImage: "arrow.down.circle")
                            }
                        }
                    }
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
            if let progress = downloads.progress(
                sourceID: source.id, mangaKey: manga.key,
                chapterKey: chapter.key) {
                Text("下载中 \(Int(progress * 100))%")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else if downloads.isDownloaded(
                sourceID: source.id, mangaKey: manga.key,
                chapterKey: chapter.key) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundColor(.green)
                    .accessibilityLabel("已下载")
            }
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

    private func downloadChapter(_ chapter: AidokuChapter) async {
        guard let runner else { return }
        await downloads.download(sourceID: source.id, manga: manga,
                                 chapter: chapter, runner: runner)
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
        // 先渲染缓存的详情+章节，后台再刷新，网络差也不白屏
        if (manga.chapters ?? []).isEmpty,
           let cached = runner.cachedManga(key: manga.key) {
            manga = merged(initial: manga, updated: cached)
        }
        isLoading = true
        errorMessage = nil
        do {
            let updated = try await runner.mangaUpdate(manga,
                                                       needsDetails: true,
                                                       needsChapters: true)
            manga = merged(initial: manga, updated: updated)
        } catch {
            // 有缓存章节时刷新失败不报错，继续看缓存
            if (manga.chapters ?? []).isEmpty {
                errorMessage = error.localizedDescription
            }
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

