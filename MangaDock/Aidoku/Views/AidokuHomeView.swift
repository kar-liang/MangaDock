import SwiftUI
import UIKit

/// 图源入口已并入资源库（3.46），这里只保留已安装源图标组件。

// MARK: - 已安装源图标

/// 已安装源的本地图标（安装时落盘的 icon 文件）。
/// 文件可能不存在（源包没带图标），退回占位图，不报错。
struct AidokuSourceIconView: View {
    let source: InstalledAidokuSource
    var size: CGFloat = 44

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.15)
                    Image(systemName: "puzzlepiece.extension")
                        .font(.system(size: size * 0.45, weight: .light))
                        .foregroundColor(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        // id+版本作任务键：更新源后图标文件变了，要重读
        .task(id: "\(source.id)-\(source.version)") {
            if let url = source.iconURL {
                image = UIImage(contentsOfFile: url.path)
            } else {
                image = nil
            }
        }
    }
}

// MARK: - P6：源首页（get_home）

/// 源首页：渲染 get_home 返回的组件。源没实现 Home trait
/// 时明说未提供，不假装空白。漫画条目点进详情，
/// listing 点进 listing 浏览，url 外链打开。
struct AidokuSourceHomeView: View {
    let source: InstalledAidokuSource

    @State private var runner: AidokuSourceRunner?
    @State private var layout: AidokuHomeLayout?
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载首页…")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                ErrorStateView(message: errorMessage) {
                    Task { await load() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let layout, !layout.components.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(Array(layout.components.enumerated()),
                                id: \.offset) { _, component in
                            componentView(component)
                        }
                    }
                    .padding(.vertical, 16)
                }
                .refreshable { await load() }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "house")
                        .font(.system(size: 36, weight: .light))
                        .foregroundColor(.secondary)
                    Text("这个图源没有提供首页。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("\(source.name) 首页")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if layout == nil && errorMessage == nil {
                await load()
            }
        }
    }

    @MainActor
    private func load() async {
        isLoading = layout == nil
        do {
            let resolved = try AidokuSourceStore.shared
                .runner(for: source.id)
            runner = resolved
            layout = try await resolved.home()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    @ViewBuilder
    private func componentView(
        _ component: AidokuHomeComponent) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title = component.title, !title.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.headline)
                    if let subtitle = component.subtitle,
                       !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    listingLink(for: component.value)
                }
                .padding(.horizontal, 16)
            }
            componentBody(component.value)
        }
    }

    @ViewBuilder
    private func listingLink(
        for value: AidokuHomeComponentValue) -> some View {
        let listing: AidokuListing? = {
            switch value {
            case .scroller(_, let found): return found
            case .mangaList(_, _, _, let found): return found
            case .mangaChapterList(_, _, let found): return found
            default: return nil
            }
        }()
        if let listing {
            NavigationLink {
                AidokuListingView(source: source, listing: listing)
            } label: {
                Text("查看全部")
                    .font(.footnote)
            }
        }
    }

    @ViewBuilder
    private func componentBody(
        _ value: AidokuHomeComponentValue) -> some View {
        switch value {
        case .imageScroller(let links, _, _, _):
            linkScroller(links)
        case .bigScroller(let entries, _):
            mangaScroller(entries)
        case .scroller(let entries, _):
            linkScroller(entries)
        case .mangaList(let ranking, _, let entries, _):
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(entries.enumerated()),
                        id: \.offset) { index, link in
                    linkRow(link, rank: ranking ? index + 1 : nil)
                }
            }
            .padding(.horizontal, 16)
        case .mangaChapterList(_, let entries, _):
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(entries.enumerated()),
                        id: \.offset) { _, entry in
                    NavigationLink {
                        AidokuMangaView(source: source,
                                        initialManga: entry.manga)
                            .hidesRootBar()
                    } label: {
                        HStack(spacing: 12) {
                            AsyncCoverView(
                                runner: runner,
                                cover: entry.manga.cover,
                                title: entry.manga.title)
                                .frame(width: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.manga.title)
                                    .font(.subheadline)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Text(entry.chapter.displayTitle)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        case .filters(let items):
            // 筛选链接本期只展示：带筛选值进浏览页的通道
            // 还没接，不做假按钮
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(items.enumerated()),
                            id: \.offset) { _, item in
                        Text(item.title)
                            .font(.footnote)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(Color.secondary.opacity(0.12),
                                        in: Capsule())
                    }
                }
                .padding(.horizontal, 16)
            }
        case .links(let links):
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(links.enumerated()),
                        id: \.offset) { _, link in
                    linkRow(link, rank: nil)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func linkScroller(_ links: [AidokuHomeLink]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(Array(links.enumerated()),
                        id: \.offset) { _, link in
                    linkCell(link)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func mangaScroller(_ entries: [AidokuManga]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(Array(entries.enumerated()),
                        id: \.element.id) { _, manga in
                    NavigationLink {
                        AidokuMangaView(source: source,
                                        initialManga: manga)
                            .hidesRootBar()
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            AsyncCoverView(runner: runner,
                                           cover: manga.cover,
                                           title: manga.title)
                                .frame(width: 120)
                            Text(manga.title)
                                .font(.caption)
                                .foregroundColor(.primary)
                                .lineLimit(2)
                                .frame(width: 120, alignment: .leading)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private func linkCell(_ link: AidokuHomeLink) -> some View {
        let cell = VStack(alignment: .leading, spacing: 6) {
            AsyncCoverView(runner: runner, cover: link.imageURL,
                           title: link.title)
                .frame(width: 110)
            Text(link.title)
                .font(.caption)
                .foregroundColor(.primary)
                .lineLimit(2)
                .frame(width: 110, alignment: .leading)
            if let subtitle = link.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .frame(width: 110, alignment: .leading)
            }
        }
        .contentShape(Rectangle())
        switch link.value {
        case .manga(let manga):
            NavigationLink {
                AidokuMangaView(source: source, initialManga: manga)
                    .hidesRootBar()
            } label: { cell }
            .buttonStyle(.plain)
        case .listing(let listing):
            NavigationLink {
                AidokuListingView(source: source, listing: listing)
            } label: { cell }
            .buttonStyle(.plain)
        case .url(let urlString):
            if let url = URL(string: urlString) {
                Link(destination: url) { cell }
                    .buttonStyle(.plain)
            } else {
                cell
            }
        case nil:
            cell
        }
    }

    @ViewBuilder
    private func linkRow(_ link: AidokuHomeLink,
                         rank: Int?) -> some View {
        let row = HStack(spacing: 12) {
            if let rank {
                Text("\(rank)")
                    .font(.headline)
                    .foregroundColor(.secondary)
                    .frame(width: 28)
            }
            AsyncCoverView(runner: runner, cover: link.imageURL,
                           title: link.title)
                .frame(width: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(link.title)
                    .font(.subheadline)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                if let subtitle = link.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        switch link.value {
        case .manga(let manga):
            NavigationLink {
                AidokuMangaView(source: source, initialManga: manga)
                    .hidesRootBar()
            } label: { row }
            .buttonStyle(.plain)
        case .listing(let listing):
            NavigationLink {
                AidokuListingView(source: source, listing: listing)
            } label: { row }
            .buttonStyle(.plain)
        case .url(let urlString):
            if let url = URL(string: urlString) {
                Link(destination: url) { row }
                    .buttonStyle(.plain)
            } else {
                row
            }
        case nil:
            row
        }
    }
}

// MARK: - P6：listing 浏览（get_manga_list）

struct AidokuListingView: View {
    let source: InstalledAidokuSource
    let listing: AidokuListing

    @State private var runner: AidokuSourceRunner?
    @State private var entries: [AidokuManga] = []
    @State private var page = 1
    @State private var hasNextPage = false
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if isLoading && entries.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载…")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, entries.isEmpty {
                ErrorStateView(message: errorMessage) {
                    Task { await loadPage(1, replacing: true) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                Text("这个列表下没有漫画。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: LibraryGrid.columns,
                              spacing: 16) {
                        ForEach(Array(entries.enumerated()),
                                id: \.element.id) { index, manga in
                            NavigationLink {
                                AidokuMangaView(source: source,
                                                initialManga: manga)
                                    .hidesRootBar()
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    AsyncCoverView(
                                        runner: runner,
                                        cover: manga.cover,
                                        title: manga.title)
                                    Text(manga.title)
                                        .font(.caption)
                                        .foregroundColor(.primary)
                                        .lineLimit(2)
                                        .frame(maxWidth: .infinity,
                                               minHeight: 32,
                                               alignment: .topLeading)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onAppear {
                                if index == entries.count - 1,
                                   hasNextPage, !isLoading {
                                    Task {
                                        await loadPage(page + 1,
                                                       replacing: false)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .refreshable { await loadPage(1, replacing: true) }
            }
        }
        .navigationTitle(listing.name.isEmpty ? source.name : listing.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if entries.isEmpty && !isLoading && errorMessage == nil {
                await loadPage(1, replacing: true)
            }
        }
    }

    @MainActor
    private func loadPage(_ targetPage: Int, replacing: Bool) async {
        guard !isLoading else { return }
        isLoading = true
        do {
            let resolved: AidokuSourceRunner
            if let runner {
                resolved = runner
            } else {
                resolved = try AidokuSourceStore.shared
                    .runner(for: source.id)
                runner = resolved
            }
            let result = try await resolved.mangaList(
                listing: listing, page: targetPage)
            if replacing {
                entries = result.entries
            } else {
                let known = Set(entries.map(\.id))
                entries += result.entries.filter {
                    !known.contains($0.id)
                }
            }
            page = targetPage
            hasNextPage = result.hasNextPage
            errorMessage = nil
        } catch {
            if replacing {
                errorMessage = error.localizedDescription
            }
        }
        isLoading = false
    }
}
