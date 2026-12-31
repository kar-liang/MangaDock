import SwiftUI

/// 听书 Tab：继续收听 + 当前书库的书单（默认直达书单，不再先点书库，
/// Yuan 2026-12-14 定）→ 书详情。多书库时顶部可切换，记住上次用的书库。
/// 数据全部来自当前 ABS 账号；账号管理在资源库，这里只读。

/// 听书首页本地快照：冷启动先显示上次的书库/继续收听/书单第一页，
/// 再后台刷新——此前每次重开 App 都要等三路请求回来才有内容，
/// 空白转圈约 1 秒（Yuan 2026-12-15 反馈）。快照按账号存
/// Caches/listen-home/，封面另有 ListenCoverCache 两级缓存
enum ListenHomeCache {
    struct Snapshot: Codable {
        var libraries: [ABSLibrary] = []
        var inProgress: [CachedInProgress] = []
        var pages: [String: CachedPage] = [:]
    }

    struct CachedInProgress: Codable {
        var item: ABSBookListItem
        var progress: ABSProgress?
    }

    struct CachedPage: Codable {
        var items: [ABSBookListItem]
        var total: Int
    }

    private static func fileURL(accountId: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("listen-home", isDirectory: true)
        return dir.appendingPathComponent("\(accountId).json")
    }

    static func load(accountId: String) -> Snapshot? {
        guard let data = try? Data(contentsOf: fileURL(accountId: accountId)) else {
            return nil
        }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    static func save(_ snapshot: Snapshot, accountId: String) {
        let url = fileURL(accountId: accountId)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func savePage(_ page: CachedPage, libraryId: String, accountId: String) {
        var snapshot = load(accountId: accountId) ?? Snapshot()
        snapshot.pages[libraryId] = page
        save(snapshot, accountId: accountId)
    }
}

@MainActor
final class ListenLibraryStore: ObservableObject {
    struct InProgressBook: Identifiable {
        var item: ABSBookListItem
        var progress: ABSProgress?
        var id: String { item.id }
    }

    @Published private(set) var libraries: [ABSLibrary] = []
    @Published private(set) var inProgress: [InProgressBook] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private var loadedAccountId: String?

    func load(account: ABSAccountStore.Account, force: Bool = false) async {
        guard force || loadedAccountId != account.id || libraries.isEmpty else { return }
        guard let client = ABSAccountStore.shared.client(for: account) else { return }
        // 先上快照：冷启动立刻有内容，转圈只在无缓存时出现。
        // 换账号时旧账号的书库不能留着闪一下，先清掉再上新账号快照
        if loadedAccountId != account.id {
            let snapshot = ListenHomeCache.load(accountId: account.id)
            libraries = snapshot?.libraries ?? []
            inProgress = (snapshot?.inProgress ?? []).map {
                InProgressBook(item: $0.item, progress: $0.progress)
            }
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            async let librariesTask = client.libraries()
            async let progressTask = client.itemsInProgress()
            async let meTask = client.me()
            let allLibraries = try await librariesTask
            let progressItems = try await progressTask
            let me = try await meTask
            libraries = allLibraries.filter(\.isBookLibrary)
                .sorted { ($0.displayOrder ?? 0) < ($1.displayOrder ?? 0) }
            let progressById = Dictionary(
                uniqueKeysWithValues: (me.mediaProgress ?? []).map { ($0.libraryItemId, $0) })
            inProgress = progressItems
                .filter { item in
                    guard let progress = progressById[item.id] else { return true }
                    return !progress.isFinished
                }
                .map { InProgressBook(item: $0, progress: progressById[$0.id]) }
            loadedAccountId = account.id
            var snapshot = ListenHomeCache.load(accountId: account.id)
                ?? ListenHomeCache.Snapshot()
            snapshot.libraries = libraries
            snapshot.inProgress = inProgress.map {
                ListenHomeCache.CachedInProgress(item: $0.item, progress: $0.progress)
            }
            ListenHomeCache.save(snapshot, accountId: account.id)
            // 真实流量成功了，资源库卡片直接点绿，不再额外探测
            ABSStatusStore.shared.markOnline(account.id)
        } catch {
            errorMessage = error.localizedDescription
            if let absError = error as? ABSClient.ABSError, absError == .authFailed {
                ABSAccountStore.shared.markAuthFailed(account.id)
            }
        }
    }
}

struct ListenHomeView: View {
    @ObservedObject var accountStore: ABSAccountStore
    var onGoToLibrary: () -> Void
    var onOpenPlayer: () -> Void

    @StateObject private var store = ListenLibraryStore()
    @Environment(ListenPlayerEngine.self) private var engine
    @State private var selectedLibraryId: String?
    @State private var query = ""
    @State private var refreshToken = 0

    /// 当前书库：上次用的优先，没有就第一个
    private var selectedLibrary: ABSLibrary? {
        store.libraries.first { $0.id == selectedLibraryId } ?? store.libraries.first
    }

    private func lastLibraryKey(accountId: String) -> String {
        "mangadock.abs.lastLibrary.\(accountId)"
    }

    var body: some View {
        NavigationStack {
            Group {
                if let account = accountStore.activeAccount {
                    content(account: account)
                } else {
                    noAccountState
                }
            }
            .navigationTitle("听书")
            .toolbar {
                if accountStore.accounts.count > 1 {
                    ToolbarItem(placement: .topBarTrailing) {
                        accountMenu
                    }
                }
            }
        }
    }

    private var accountMenu: some View {
        Menu {
            ForEach(accountStore.accounts) { account in
                Button {
                    accountStore.setActive(account.id)
                } label: {
                    Label(account.title,
                          systemImage: account.id == accountStore.activeAccountId
                              ? "checkmark" : "person")
                }
            }
        } label: {
            Image(systemName: "person.crop.circle")
        }
    }

    private var noAccountState: some View {
        VStack(spacing: 14) {
            Image(systemName: "headphones")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("还没有 Audiobookshelf 服务器")
                .font(.headline)
            Text("到「资源库」里添加你的 ABS 服务器，地址和账号只存在这台手机上。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("去资源库添加") { onGoToLibrary() }
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 32)
    }

    private func content(account: ABSAccountStore.Account) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let error = store.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .padding(.horizontal)
                }
                if query.isEmpty && !store.inProgress.isEmpty {
                    continueSection(account: account)
                }
                booksSection(account: account)
                if store.isLoading && store.libraries.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView("正在连接服务器…")
                        Spacer()
                    }
                    .padding(.top, 40)
                }
            }
            .padding(.vertical)
        }
        .searchable(text: $query, prompt: "搜索书名/作者")
        .refreshable {
            await store.load(account: account, force: true)
            refreshToken += 1
        }
        .task(id: account.id) {
            query = ""
            selectedLibraryId = UserDefaults.standard
                .string(forKey: lastLibraryKey(accountId: account.id))
            await store.load(account: account)
        }
        .onReceive(NotificationCenter.default.publisher(for: .backupDidRestore)) { _ in
            // 备份恢复后账号/书库可能已换，强制重拉（快照已随恢复更新）
            selectedLibraryId = UserDefaults.standard
                .string(forKey: lastLibraryKey(accountId: account.id))
            refreshToken += 1
            Task { await store.load(account: account, force: true) }
        }
    }

    /// 书单区：默认直达当前书库的书，不再多点一步进书库
    @ViewBuilder
    private func booksSection(account: ABSAccountStore.Account) -> some View {
        if let library = selectedLibrary {
            VStack(alignment: .leading, spacing: 12) {
                libraryHeader(library: library, account: account)
                ListenBookGridSection(library: library, account: account,
                                      query: $query, refreshToken: refreshToken,
                                      onOpenPlayer: onOpenPlayer)
            }
        } else if !store.isLoading {
            Text("这个账号下没有有声书书库。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
        }
    }

    private func libraryHeader(library: ABSLibrary,
                               account: ABSAccountStore.Account) -> some View {
        HStack(spacing: 8) {
            Text(library.name)
                .font(.title3.weight(.semibold))
            if store.libraries.count > 1 {
                Menu {
                    ForEach(store.libraries) { candidate in
                        Button {
                            selectedLibraryId = candidate.id
                            UserDefaults.standard.set(
                                candidate.id,
                                forKey: lastLibraryKey(accountId: account.id))
                        } label: {
                            Label(candidate.name,
                                  systemImage: candidate.id == library.id
                                      ? "checkmark" : "books.vertical")
                        }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal)
    }

    private func continueSection(account: ABSAccountStore.Account) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("继续收听")
                .font(.title3.weight(.semibold))
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(store.inProgress) { entry in
                        NavigationLink {
                            ListenBookDetailView(bookId: entry.item.id, account: account,
                                                 onOpenPlayer: onOpenPlayer)
                        } label: {
                            continueCard(entry, account: account)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func continueCard(_ entry: ListenLibraryStore.InProgressBook,
                              account: ABSAccountStore.Account) -> some View {
        let progress = entry.progress
        let fraction = progress.map { $0.duration > 0 ? min(1, $0.currentTime / $0.duration) : 0 } ?? 0
        let remaining = progress.map { max(0, $0.duration - $0.currentTime) } ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            ListenCoverImage(accountId: account.id, bookId: entry.item.id,
                             url: coverURL(account: account, item: entry.item))
                .frame(width: 120, height: 120)
            Text(entry.item.title)
                .font(.subheadline.weight(.medium))
                // 预留两行：一行标题的卡进度条/还剩时长与两行标题对齐
                .lineLimit(2, reservesSpace: true)
                .frame(width: 120, alignment: .leading)
            ProgressView(value: fraction)
                .frame(width: 120)
            Text(remaining > 0 ? "还剩 \(formatListenTime(remaining))" : "未开始")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        // 整卡可点：标题右侧和行间空白不补命中形状会点不动
        .contentShape(Rectangle())
    }

    private func coverURL(account: ABSAccountStore.Account,
                          item: ABSBookListItem) -> URL? {
        guard item.hasCover else { return nil }
        return ABSAccountStore.shared.client(for: account)?.coverURL(itemId: item.id)
    }
}

// MARK: - 书单网格（分页 + 搜索，嵌在听书首页）

/// 当前书库的书单：网格分页浏览 + 搜索。嵌在首页滚动区里，
/// 不再是单独一页（默认直达书单，少点一步）。
struct ListenBookGridSection: View {
    let library: ABSLibrary
    let account: ABSAccountStore.Account
    @Binding var query: String
    var refreshToken: Int
    var onOpenPlayer: () -> Void

    @State private var items: [ABSBookListItem] = []
    @State private var total = 0
    @State private var page = 0
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchResults: [ABSBookDetail]?
    @State private var searchTask: Task<Void, Never>?
    @State private var loadedLibraryId: String?

    private let pageSize = 50

    var body: some View {
        Group {
            if let searchResults {
                searchList(searchResults)
            } else {
                browseGrid
            }
        }
        .onChange(of: query) { _, newValue in
            scheduleSearch(newValue)
        }
        .onChange(of: library.id) { _, _ in
            // 切书库后搜索结果也要跟着换库重搜
            scheduleSearch(query)
        }
        .task(id: "\(library.id)-\(refreshToken)") {
            if loadedLibraryId != library.id {
                // 先上快照第一页，刷新在后台进行，不再空白转圈
                if let page = ListenHomeCache.load(accountId: account.id)?.pages[library.id] {
                    items = page.items
                    total = page.total
                } else {
                    items = []
                    total = 0
                }
                loadedLibraryId = library.id
            }
            await loadFirstPage(force: true)
        }
    }

    private var browseGrid: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 16)],
                      spacing: 18) {
                ForEach(items) { item in
                    NavigationLink {
                        ListenBookDetailView(bookId: item.id, account: account,
                                             onOpenPlayer: onOpenPlayer)
                    } label: {
                        bookCell(item)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if item.id == items.last?.id {
                            Task { await loadNextPage() }
                        }
                    }
                }
            }
            .padding(.horizontal)
            if isLoading && items.isEmpty {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .padding()
            }
        }
    }

    private func bookCell(_ item: ABSBookListItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ListenCoverImage(accountId: account.id, bookId: item.id,
                             url: item.hasCover
                                 ? ABSAccountStore.shared.client(for: account)?.coverURL(itemId: item.id)
                                 : nil)
                .aspectRatio(1, contentMode: .fit)
            Text(item.title)
                .font(.caption.weight(.medium))
                // 预留两行：一行标题的格子作者行与两行标题对齐
                // （Yuan 2026-12-31 截图：一世之尊一行、旁边三体两行）
                .lineLimit(2, reservesSpace: true)
            if !item.authorName.isEmpty {
                Text(item.authorName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        // 整格可点：标题右侧和行间空白不补命中形状会点不动
        .contentShape(Rectangle())
    }

    private func searchList(_ results: [ABSBookDetail]) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if results.isEmpty {
                Text("没有搜到")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)
            }
            ForEach(results) { book in
                NavigationLink {
                    ListenBookDetailView(bookId: book.id, account: account,
                                         preloaded: book, onOpenPlayer: onOpenPlayer)
                } label: {
                    HStack(spacing: 12) {
                        ListenCoverImage(accountId: account.id, bookId: book.id,
                                         url: book.hasCover
                                             ? ABSAccountStore.shared.client(for: account)?.coverURL(itemId: book.id)
                                             : nil)
                            .frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(book.title).font(.subheadline.weight(.medium)).lineLimit(1)
                            if !book.authorText.isEmpty {
                                Text(book.authorText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 76)
            }
        }
    }

    private func loadFirstPage(force: Bool = false) async {
        guard force || items.isEmpty else { return }
        page = 0
        await loadPage(0, replace: true)
    }

    private func loadNextPage() async {
        guard !isLoading, items.count < total else { return }
        await loadPage(page + 1, replace: false)
    }

    private func loadPage(_ target: Int, replace: Bool) async {
        guard !isLoading,
              let client = ABSAccountStore.shared.client(for: account) else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await client.items(libraryId: library.id, page: target, limit: pageSize)
            total = result.total
            page = target
            if replace {
                items = result.items
                ListenHomeCache.savePage(
                    ListenHomeCache.CachedPage(items: result.items, total: result.total),
                    libraryId: library.id, accountId: account.id)
            } else {
                let known = Set(items.map(\.id))
                items.append(contentsOf: result.items.filter { !known.contains($0.id) })
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func scheduleSearch(_ text: String) {
        searchTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = nil
            return
        }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled,
                  let client = ABSAccountStore.shared.client(for: account) else { return }
            let results = try? await client.search(libraryId: library.id, query: trimmed)
            guard !Task.isCancelled else { return }
            searchResults = results ?? []
        }
    }
}

// MARK: - 书详情

struct ListenBookDetailView: View {
    let bookId: String
    let account: ABSAccountStore.Account
    var preloaded: ABSBookDetail? = nil
    var onOpenPlayer: () -> Void

    @Environment(ListenPlayerEngine.self) private var engine
    @State private var detail: ABSBookDetail?
    @State private var progress: ABSProgress?
    @State private var isLoading = false
    @State private var errorMessage: String?
    /// 0 = 信息，1 = 章节（Yuan 2026-12-15 定：信息与章节分两页，
    /// 不再一页长滚；听过一半的书默认落在章节页）
    @State private var segment = 0
    @State private var segmentInitialized = false

    var body: some View {
        // 根视图必须是常在的真实视图（ZStack）：3.33 用 Group + 全空
        // 条件分支时 .task 分发到不存在的子视图上、加载永不启动，
        // 详情页整页空白（Yuan 2026-12-15 录屏）。默认分支给转圈，
        // 任何状态下都有真实视图挂着
        ZStack {
            if let detail {
                content(detail)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.bordered)
                }
                .padding(.top, 60)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ProgressView("正在载入…").padding(.top, 60)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .navigationTitle(detail?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let preloaded { detail = preloaded }
            await load()
        }
    }

    private func content(_ book: ABSBookDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            header(book)
            playButton(book)
            segmentPicker
            TabView(selection: $segment) {
                infoPage(book).tag(0)
                chapterPage(book).tag(1)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .padding(.top, 12)
    }

    /// 信息/章节切换（胶囊分段，照 DS 的样子只做两段）
    private var segmentPicker: some View {
        HStack(spacing: 0) {
            ForEach(0..<2, id: \.self) { value in
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { segment = value }
                } label: {
                    Text(value == 0 ? "信息" : "章节")
                        .font(.subheadline.weight(segment == value ? .semibold : .regular))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(segment == value ? Color.white : Color.clear,
                                    in: Capsule())
                        .foregroundStyle(segment == value ? Color.black : Color.secondary)
                        // 未选中段背景是透明色，不补命中形状的话只有
                        // 文字本身能点（Yuan 2026-12-21 真机报的空白无响应）
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(segment == value ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Color.gray.opacity(0.15), in: Capsule())
        .padding(.horizontal)
    }

    private func infoPage(_ book: ABSBookDetail) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                infoRows(book)
                if let description = book.media.metadata.description,
                   !description.isEmpty {
                    Text("简介")
                        .font(.headline)
                    Text(Self.cleanDescription(description))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 24)
        }
    }

    private func infoRows(_ book: ABSBookDetail) -> some View {
        let metadata = book.media.metadata
        return VStack(alignment: .leading, spacing: 8) {
            if !book.authorText.isEmpty { infoRow("作者", book.authorText) }
            if !book.narratorText.isEmpty { infoRow("演播", book.narratorText) }
            if let series = metadata.series.first {
                infoRow("系列", series.name + (series.sequence.map { " · 第\($0)本" } ?? ""))
            }
            if let publisher = metadata.publisher, !publisher.isEmpty {
                infoRow("出版社", publisher)
            }
            if let year = metadata.publishedYear, !year.isEmpty {
                infoRow("出版年", year)
            }
            if !metadata.genres.isEmpty {
                infoRow("分类", metadata.genres.joined(separator: "、"))
            }
            infoRow("章节", "\(book.media.chapters.count) 章")
            infoRow("总时长", formatListenTime(book.totalDuration))
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .leading)
            Text(value)
                .font(.subheadline)
            Spacer(minLength: 0)
        }
    }

    /// 简介清洗：ABS 简介常带 HTML 实体与标签（&gt;、<br> 等），
    /// 直接显示会露出原文；实体解码 + 换行标签转换 + 其余标签去掉
    static func cleanDescription(_ raw: String) -> String {
        var text = raw
        let entities: [(String, String)] = [
            ("&gt;", ">"), ("&lt;", "<"), ("&quot;", "\""),
            ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "),
            ("&amp;", "&"),
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        text = text.replacingOccurrences(
            of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(
            of: "(?i)<p[^>]*>", with: "\n\n", options: .regularExpression)
        text = text.replacingOccurrences(
            of: "(?i)</p>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(
            of: "<[^>]+>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(
            of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func header(_ book: ABSBookDetail) -> some View {
        HStack(alignment: .top, spacing: 16) {
            ListenCoverImage(accountId: account.id, bookId: book.id,
                             url: book.hasCover
                                 ? ABSAccountStore.shared.client(for: account)?.coverURL(itemId: book.id)
                                 : nil,
                             cornerRadius: 10)
                .frame(width: 110, height: 110)
            VStack(alignment: .leading, spacing: 5) {
                Text(book.title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(3)
                if !book.authorText.isEmpty {
                    Text(book.authorText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if !book.narratorText.isEmpty {
                    Text("演播：\(book.narratorText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let series = book.media.metadata.series.first {
                    Text("系列：\(series.name)\(series.sequence.map { " · 第\($0)本" } ?? "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("共 \(book.media.chapters.count) 章 · \(formatListenTime(book.totalDuration))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let progress {
                    if progress.isFinished {
                        Label("已听完", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else if progress.currentTime > 0 {
                        Text("已听 \(Int(progress.progress * 100))% · 还剩 \(formatListenTime(max(0, progress.duration - progress.currentTime)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal)
    }

    private func playButton(_ book: ABSBookDetail) -> some View {
        HStack(spacing: 12) {
            Button {
                engine.play(book: book, account: account)
                onOpenPlayer()
            } label: {
                Label(progress != nil && !(progress?.isFinished ?? false) && (progress?.currentTime ?? 0) > 0
                          ? "继续收听" : "播放",
                      systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Menu {
                if progress?.isFinished == true {
                    Button("标为未听", systemImage: "arrow.counterclockwise") {
                        Task { await setFinished(false, book: book) }
                    }
                } else {
                    Button("标为听完", systemImage: "checkmark.circle") {
                        Task { await setFinished(true, book: book) }
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title2)
            }
        }
        .padding(.horizontal)
    }

    private func chapterPage(_ book: ABSBookDetail) -> some View {
        let progressChapter = Self.progressChapterIndex(
            progress: progress, chapters: book.media.chapters)
        return ScrollViewReader { proxy in
            ScrollView {
                if book.media.chapters.isEmpty {
                    Text("这本书没有章节信息，整本连续播放。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.top, 12)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(book.media.chapters.enumerated()), id: \.offset) { index, chapter in
                            chapterRow(book, index: index, chapter: chapter,
                                       progressChapter: progressChapter)
                                .id(index)
                        }
                    }
                    .padding(.bottom, 24)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let target = locateTargetChapter(book) {
                    let isPlaying = engine.bookId == book.id
                    Button {
                        locateCurrentChapter(proxy, target: target)
                    } label: {
                        Label(isPlaying ? "当前章" : "上次听到",
                              systemImage: isPlaying ? "waveform" : "bookmark.fill")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(16)
                }
            }
            .onAppear {
                if let target = locateTargetChapter(book) {
                    locateCurrentChapter(proxy, target: target)
                }
            }
            .onChange(of: segment) { _, newValue in
                if newValue == 1, let target = locateTargetChapter(book) {
                    locateCurrentChapter(proxy, target: target)
                }
            }
        }
    }

    /// 章节页要定位到的章节：在播的书用引擎当前章，
    /// 没在播的书用服务端进度落点（听过一半的书进详情
    /// 直接落在上次那章，而不是从第一章开始找）
    private func locateTargetChapter(_ book: ABSBookDetail) -> Int? {
        if engine.bookId == book.id { return engine.chapterIndex }
        return Self.progressChapterIndex(progress: progress,
                                         chapters: book.media.chapters)
    }

    /// 按服务端进度算上次听到的章节。已听完不算（重听从头，
    /// 落信息页）；落点在章节缝隙时归下一章，与引擎口径一致
    static func progressChapterIndex(progress: ABSProgress?,
                                     chapters: [ABSChapter]) -> Int? {
        guard let progress, !progress.isFinished,
              progress.currentTime > 0, !chapters.isEmpty else { return nil }
        for (index, chapter) in chapters.enumerated()
        where progress.currentTime < chapter.end {
            return index
        }
        return chapters.count - 1
    }

    /// 滚到目标章：LazyVStack 远跳靠估算，重复 scrollTo 几次逼近
    /// （章节行等高，估算收敛快，不像歌词行那样需要逐帧校验）
    private func locateCurrentChapter(_ proxy: ScrollViewProxy, target: Int) {
        Task { @MainActor in
            for _ in 0..<4 {
                proxy.scrollTo(target, anchor: .center)
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func chapterRow(_ book: ABSBookDetail, index: Int,
                            chapter: ABSChapter,
                            progressChapter: Int?) -> some View {
        let isCurrent = engine.bookId == book.id && engine.chapterIndex == index
        let isProgress = !isCurrent && engine.bookId != book.id
            && progressChapter == index
        let highlighted = isCurrent || isProgress
        return Button {
            engine.play(book: book, account: account, startChapter: index)
            onOpenPlayer()
        } label: {
            HStack(spacing: 12) {
                Text("\(index + 1)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
                    .frame(width: 36, alignment: .trailing)
                Text(chapter.title)
                    .font(.subheadline.weight(highlighted ? .semibold : .regular))
                    .foregroundStyle(highlighted ? Color.accentColor : Color.primary)
                    .lineLimit(1)
                Spacer()
                if isCurrent {
                    Image(systemName: "waveform")
                        .foregroundStyle(Color.accentColor)
                } else if isProgress {
                    Text("上次听到")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                } else {
                    Text(formatListenTime(chapter.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(highlighted ? Color.accentColor.opacity(0.08) : Color.clear)
        .overlay(alignment: .bottom) {
            Divider().padding(.leading, 64)
        }
    }

    private func load() async {
        guard let client = ABSAccountStore.shared.client(for: account) else {
            if detail == nil { errorMessage = "账号配置不完整，请到资源库检查" }
            return
        }
        isLoading = detail == nil
        defer { isLoading = false }
        do {
            async let detailTask = client.item(id: bookId)
            async let progressTask = client.progress(itemId: bookId)
            detail = try await detailTask
            progress = try await progressTask
            errorMessage = nil
            if !segmentInitialized {
                segmentInitialized = true
                // 在播或听过一半（未听完）的书默认落在章节页；
                // 已听完的书重听从头开始，落信息页
                if engine.bookId == bookId
                    || Self.progressChapterIndex(
                        progress: progress,
                        chapters: detail?.media.chapters ?? []) != nil {
                    segment = 1
                }
            }
        } catch {
            if detail == nil { errorMessage = error.localizedDescription }
        }
    }

    private func setFinished(_ finished: Bool, book: ABSBookDetail) async {
        guard let client = ABSAccountStore.shared.client(for: account) else { return }
        do {
            if finished {
                try await client.markFinished(itemId: book.id, duration: book.totalDuration)
            } else {
                try await client.patchProgress(itemId: book.id, currentTime: 0,
                                               duration: book.totalDuration, isFinished: false)
            }
            progress = try? await client.progress(itemId: book.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
