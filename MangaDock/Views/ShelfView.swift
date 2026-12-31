import SwiftUI

/// 书架 tab：两个分区 —— 图源漫画（Aidoku 图源加入/读过的）、
/// WebDAV。图源条目身份是 sourceID+mangaKey，
/// 存储仍在 AidokuSourceStore（shelf.json），这里只做展示与路由，
/// 不塞虚拟 URL 进 WebDAV 体系，备份/同步不受影响。
struct ShelfView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var shelf = ShelfStore.shared
    @ObservedObject private var updates = SeriesUpdateStore.shared
    @ObservedObject private var aidoku = AidokuSourceStore.shared

    @State private var query = ""

    private var isTotallyEmpty: Bool {
        shelf.entries.isEmpty && aidoku.shelf.isEmpty
    }

    // MARK: - 搜索

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func matches(_ text: String) -> Bool {
        text.localizedCaseInsensitiveContains(query.trimmingCharacters(in: .whitespaces))
    }

    private var filteredEntries: [ShelfEntry] {
        guard isSearching else { return shelf.entries }
        return shelf.entries.filter { entry in
            matches(entry.name) || (entry.item.map { matches($0.displayName) } ?? false)
        }
    }

    /// 图源书架条目：按最近阅读排序（store 里是加入顺序）。
    private var filteredAidokuEntries: [AidokuShelfEntry] {
        let sorted = aidoku.shelf.sorted { $0.updatedAt > $1.updatedAt }
        guard isSearching else { return sorted }
        return sorted.filter { matches($0.title) }
    }

    private var hasNoSearchResults: Bool {
        isSearching && filteredEntries.isEmpty
            && filteredAidokuEntries.isEmpty
    }

    /// 多个分区同时有内容才显示分区标题，单分区不加标题噪音。
    private var showSectionHeaders: Bool {
        [!filteredAidokuEntries.isEmpty,
         !filteredEntries.isEmpty].filter { $0 }.count > 1
    }

    var body: some View {
        NavigationStack {
            Group {
                if isTotallyEmpty {
                    emptyState
                } else if hasNoSearchResults {
                    noSearchResults
                } else {
                    gridContent
                }
            }
            .navigationTitle("书架")
            // 底栏显隐由 TabBarVisibility 管，根页不要声明
            // .toolbar(.visible/.hidden)，见 Components.swift
            .onAppear { TabBarVisibility.rootAppeared() }
            .onDisappear { TabBarVisibility.rootDisappeared() }
            .searchable(text: $query, prompt: "搜书名")
            .task {
                // 进书架顺手查一遍新话（10 分钟内查过就跳过）。
                // 下拉刷新是强制查，见 gridContent 的 refreshable。
                await updates.checkIfStale(entries: shelf.entries) { url in
                    store.client(for: url)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink(value: NavTarget.privateShelf) {
                        Image(systemName: "lock")
                    }
                }
            }
            .libraryNavigation()
        }
    }

    // MARK: - Empty

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "books.vertical")
                .font(.system(size: 42, weight: .light))
                .foregroundColor(.secondary)
            Text("书架还是空的")
                .font(.headline)
            Text("去「资源库」标签找到漫画，长按选「加入书架」；\n图源里加入书架或读过的漫画也会出现在这里。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noSearchResults: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 34, weight: .light))
                .foregroundColor(.secondary)
            Text("书架里没有「\(query)」")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Grid

    private var gridContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if updates.isChecking {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在检查更新…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 4)
                }

                if !filteredAidokuEntries.isEmpty {
                    if showSectionHeaders {
                        Text("图源漫画")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 4)
                            .padding(.top, 6)
                    }

                    LazyVGrid(columns: LibraryGrid.columns, spacing: 16) {
                        ForEach(filteredAidokuEntries) { entry in
                            aidokuTile(entry)
                        }
                    }
                }

                if !filteredEntries.isEmpty {
                    if showSectionHeaders {
                        Text("WebDAV")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 4)
                            .padding(.top, 6)
                    }

                    LazyVGrid(columns: LibraryGrid.columns, spacing: 16) {
                        ForEach(filteredEntries) { entry in
                            if let item = entry.item, let target = target(for: item) {
                                NavigationLink(value: target) {
                                    CoverTile(item: item, shelfAction: .toggle,
                                              newChapterCount: updates.newCount(for: item.url))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .refreshable {
            await updates.check(entries: shelf.entries) { url in
                store.client(for: url)
            }
        }
    }

    /// 图源条目：源还在就点进详情页（详情页有继续阅读），
    /// 源已卸载保留置灰不可点，长按可移除。
    @ViewBuilder
    private func aidokuTile(_ entry: AidokuShelfEntry) -> some View {
        let source = aidoku.installed.first { $0.id == entry.sourceID }
        Group {
            if let source {
                NavigationLink {
                    AidokuMangaView(
                        source: source,
                        initialManga: AidokuManga(key: entry.mangaKey,
                                                  title: entry.title,
                                                  cover: entry.cover)
                    )
                    .hidesRootBar()
                } label: {
                    AidokuShelfTile(entry: entry, sourceName: source.name)
                }
                .buttonStyle(.plain)
            } else {
                AidokuShelfTile(entry: entry, sourceName: nil)
                    .opacity(0.55)
            }
        }
        .contextMenu {
            Button {
                aidoku.hideToPrivate(sourceID: entry.sourceID,
                                     mangaKey: entry.mangaKey)
            } label: {
                Label("隐藏进隐私空间", systemImage: "lock")
            }
            Button(role: .destructive) {
                aidoku.removeShelfEntry(sourceID: entry.sourceID,
                                        mangaKey: entry.mangaKey)
            } label: {
                Label("移出书架", systemImage: "trash")
            }
        }
    }

    // MARK: - List

    /// A folder opens the chapter list; a single file goes straight to the reader.
    private func target(for item: WebDAVItem) -> NavTarget? {
        if item.isDirectory { return .series(item) }
        if item.isArchive || item.isPDF { return .comic(item) }
        return nil
    }
}


/// 主书架「图源漫画」分区的一格：封面 + 标题 + 源名/进度，
/// runner 出现时解析一次缓存，
/// 不要在 body 里反复调 runner(for:)。
private struct AidokuShelfTile: View {
    let entry: AidokuShelfEntry
    /// nil = 图源已卸载
    let sourceName: String?

    @State private var runner: AidokuSourceRunner?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AsyncCoverView(runner: runner, cover: entry.cover, title: entry.title)
            Text(entry.title)
                .font(.caption)
                // 预留两行：副标题行与两行书名对齐（同听书网格）
                .lineLimit(2, reservesSpace: true)
                .foregroundColor(.primary)
            Text(subtitle)
                .font(.caption2)
                .foregroundColor(hasProgress ? .orange : .secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .task(id: entry.sourceID) {
            runner = try? AidokuSourceStore.shared.runner(for: entry.sourceID)
        }
    }

    private var hasProgress: Bool {
        entry.chapterTitle?.isEmpty == false
    }

    private var subtitle: String {
        guard let sourceName else { return "图源已卸载" }
        guard let chapterTitle = entry.chapterTitle, !chapterTitle.isEmpty else {
            return sourceName
        }
        if entry.page > 0 {
            return "读到 \(chapterTitle) · 第\(entry.page + 1)页"
        }
        return "读到 \(chapterTitle)"
    }
}
