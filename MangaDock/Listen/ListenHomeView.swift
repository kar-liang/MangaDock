import SwiftUI

/// 听书 Tab：继续收听 + 书库 → 书列表 → 书详情。
/// 数据全部来自当前 ABS 账号；账号管理在资源库（Batch 4），这里只读。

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
                if !store.inProgress.isEmpty {
                    continueSection(account: account)
                }
                librariesSection(account: account)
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
        .refreshable {
            await store.load(account: account, force: true)
        }
        .task(id: account.id) {
            await store.load(account: account)
        }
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
                .lineLimit(2)
                .frame(width: 120, alignment: .leading)
            ProgressView(value: fraction)
                .frame(width: 120)
            Text(remaining > 0 ? "还剩 \(formatListenTime(remaining))" : "未开始")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func librariesSection(account: ABSAccountStore.Account) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("书库")
                .font(.title3.weight(.semibold))
                .padding(.horizontal)
            if store.libraries.isEmpty && !store.isLoading {
                Text("这个账号下没有有声书书库。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
            ForEach(store.libraries) { library in
                NavigationLink {
                    ListenBookListView(library: library, account: account,
                                       onOpenPlayer: onOpenPlayer)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "books.vertical.fill")
                            .foregroundStyle(.secondary)
                        Text(library.name)
                            .font(.body)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider().padding(.leading)
            }
        }
    }

    private func coverURL(account: ABSAccountStore.Account,
                          item: ABSBookListItem) -> URL? {
        guard item.hasCover else { return nil }
        return ABSAccountStore.shared.client(for: account)?.coverURL(itemId: item.id)
    }
}

// MARK: - 书列表（分页 + 搜索）

struct ListenBookListView: View {
    let library: ABSLibrary
    let account: ABSAccountStore.Account
    var onOpenPlayer: () -> Void

    @State private var items: [ABSBookListItem] = []
    @State private var total = 0
    @State private var page = 0
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var query = ""
    @State private var searchResults: [ABSBookDetail]?
    @State private var searchTask: Task<Void, Never>?

    private let pageSize = 50

    var body: some View {
        Group {
            if let searchResults {
                searchList(searchResults)
            } else {
                browseGrid
            }
        }
        .navigationTitle(library.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索书名/作者")
        .onChange(of: query) { _, newValue in
            scheduleSearch(newValue)
        }
        .task {
            await loadFirstPage()
        }
    }

    private var browseGrid: some View {
        ScrollView {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .padding()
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
            .padding()
            if isLoading {
                ProgressView().padding()
            }
        }
        .refreshable {
            await loadFirstPage(force: true)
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
                .lineLimit(2)
            if !item.authorName.isEmpty {
                Text(item.authorName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func searchList(_ results: [ABSBookDetail]) -> some View {
        List(results) { book in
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
                }
            }
        }
        .overlay {
            if results.isEmpty {
                Text("没有搜到")
                    .foregroundStyle(.secondary)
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

    var body: some View {
        ScrollView {
            if let detail {
                content(detail)
            } else if isLoading {
                ProgressView("正在载入…").padding(.top, 60)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.bordered)
                }
                .padding(.top, 60)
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
        VStack(alignment: .leading, spacing: 18) {
            header(book)
            playButton(book)
            if let description = book.media.metadata.description, !description.isEmpty {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
            chapterSection(book)
        }
        .padding(.vertical)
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

    private func chapterSection(_ book: ABSBookDetail) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("章节")
                .font(.headline)
                .padding(.horizontal)
                .padding(.bottom, 8)
            if book.media.chapters.isEmpty {
                Text("这本书没有章节信息，整本连续播放。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
            ForEach(Array(book.media.chapters.enumerated()), id: \.offset) { index, chapter in
                Button {
                    engine.play(book: book, account: account, startChapter: index)
                    onOpenPlayer()
                } label: {
                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 28, alignment: .trailing)
                        Text(chapter.title)
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer()
                        if engine.bookId == book.id, engine.chapterIndex == index {
                            Image(systemName: "waveform")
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
                Divider().padding(.leading, 56)
            }
        }
    }

    private func load() async {
        guard let client = ABSAccountStore.shared.client(for: account) else { return }
        isLoading = detail == nil
        defer { isLoading = false }
        do {
            async let detailTask = client.item(id: bookId)
            async let progressTask = client.progress(itemId: bookId)
            detail = try await detailTask
            progress = try await progressTask
            errorMessage = nil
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
