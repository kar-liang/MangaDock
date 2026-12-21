import SwiftUI

/// 书架 tab: only what you explicitly added (WebDAV items) plus any online
/// comic pages added by URL.
struct ShelfView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var shelf = ShelfStore.shared
    @ObservedObject private var webComics = WebComicStore.shared
    @ObservedObject private var updates = SeriesUpdateStore.shared

    @State private var showAddWebComic = false
    @State private var reading: WebComicSource?
    @State private var showingChapters: WebComicSource?
    @State private var query = ""

    private var isTotallyEmpty: Bool {
        shelf.entries.isEmpty && webComics.sources.isEmpty
    }

    // MARK: - 搜索

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func matches(_ text: String) -> Bool {
        text.localizedCaseInsensitiveContains(query.trimmingCharacters(in: .whitespaces))
    }

    private var filteredSources: [WebComicSource] {
        guard isSearching else { return webComics.sources }
        return webComics.sources.filter { matches($0.title) }
    }

    private var filteredEntries: [ShelfEntry] {
        guard isSearching else { return shelf.entries }
        return shelf.entries.filter { entry in
            matches(entry.name) || (entry.item.map { matches($0.displayName) } ?? false)
        }
    }

    private var hasNoSearchResults: Bool {
        isSearching && filteredSources.isEmpty && filteredEntries.isEmpty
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAddWebComic = true
                    } label: {
                        // 这是「用网址加一本在线漫画」，不是「新建」—— ＋ 号容易看成新建书架
                        Image(systemName: "link")
                    }
                    .accessibilityLabel("用网址添加在线漫画")
                }
            }
            .libraryNavigation()
            .sheet(isPresented: $showAddWebComic) {
                WebComicAddView()
            }
            .fullScreenCover(item: $reading) { source in
                WebComicReaderView(source: source)
            }
            .navigationDestination(item: $showingChapters) { source in
                WebComicChapterListView(source: source).hidesRootBar()
            }
        }
    }

    private func open(_ source: WebComicSource) {
        if source.isSeries {
            showingChapters = source
        } else {
            reading = source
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
            Text("去「资源库」标签找到漫画，长按选「加入书架」。\n也可以点右上角 ＋ 粘贴一个漫画网页地址，在线解析阅读。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)

            Button("添加在线漫画") { showAddWebComic = true }
                .buttonStyle(.bordered)
                .padding(.top, 4)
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

                if !filteredSources.isEmpty {
                    Text("在线漫画")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 4)

                    LazyVGrid(columns: LibraryGrid.columns, spacing: 16) {
                        ForEach(filteredSources) { source in
                            Button {
                                open(source)
                            } label: {
                                webComicTile(source)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    webComics.remove(source)
                                } label: {
                                    Label("移除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                if !filteredEntries.isEmpty {
                    if !filteredSources.isEmpty {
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

    private func webComicTile(_ source: WebComicSource) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(0.72, contentMode: .fit)
                .overlay {
                    if let cover = source.cover, let base = source.url {
                        WebComicImage(url: cover, referer: base, aspect: 0.72)
                    } else {
                        ZStack {
                            Color(white: 0.22)
                            Image(systemName: "globe")
                                .font(.system(size: 24))
                                .foregroundColor(.white.opacity(0.45))
                        }
                    }
                }
                .overlay(alignment: .bottom) {
                    if source.hasProgress {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Color.black.opacity(0.5)
                                Color.orange
                                    .frame(width: geo.size.width * progressFraction(source))
                            }
                        }
                        .frame(height: 3)
                        .clipShape(Capsule())
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text(source.title)
                .font(.caption)
                .lineLimit(2)
                .foregroundColor(.primary)
            Text(source.hasProgress ? source.progressText : (source.url?.host ?? ""))
                .font(.caption2)
                .foregroundColor(source.hasProgress ? .orange : .secondary)
                .lineLimit(1)
        }
        // 整格可点：标题右侧和行间空白不补命中形状会点不动
        .contentShape(Rectangle())
    }

    private func progressFraction(_ source: WebComicSource) -> CGFloat {
        guard source.pageCount > 0 else { return 0 }
        return min(1, max(0, CGFloat(source.lastPage + 1) / CGFloat(source.pageCount)))
    }

    // MARK: - List

    /// A folder opens the chapter list; a single file goes straight to the reader.
    private func target(for item: WebDAVItem) -> NavTarget? {
        if item.isDirectory { return .series(item) }
        if item.isArchive || item.isPDF { return .comic(item) }
        return nil
    }
}
