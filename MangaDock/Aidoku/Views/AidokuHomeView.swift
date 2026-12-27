import SwiftUI
import UIKit

/// 图源 Tab 主页：上半是图源书架（加入书架的漫画 + 读到哪章），
/// 下半是已安装图源列表，右上角 ＋ 去目录页添加新源。
///
/// 书架和已安装列表都直接读 `AidokuSourceStore.shared` 的 @Published，
/// 安装/删除/记录进度后这里自动刷新，不用自己维护一份副本。
struct AidokuHomeView: View {
    @ObservedObject private var store = AidokuSourceStore.shared

    /// 书架按最近阅读排序 —— store 里存的是加入顺序，
    /// 主页展示「最近在看的在最前」更顺手。
    private var shelfEntries: [AidokuShelfEntry] {
        store.shelf.sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.installed.isEmpty && store.shelf.isEmpty {
                    emptyState
                } else {
                    listContent
                }
            }
            .navigationTitle("图源")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        AidokuCatalogView().hidesRootBar()
                    } label: {
                        Image(systemName: "plus")
                            // 工具栏按钮默认命中区偏小，撑到 44pt 好点
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("添加图源")
                }
            }
        }
    }

    // MARK: - 空状态

    /// 一个源都没装时整页引导：直接给社区源列表的入口，
    /// 不让用户对着空白页猜下一步（目录页默认就是社区列表）。
    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 44, weight: .light))
                .foregroundColor(.secondary)
            Text("还没有图源")
                .font(.headline)
            Text("添加社区图源后，就能在这里浏览和追漫画了。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            NavigationLink {
                AidokuCatalogView().hidesRootBar()
            } label: {
                Text("添加社区图源")
                    .frame(minWidth: 160, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 列表

    private var listContent: some View {
        List {
            shelfSection
            sourcesSection
        }
    }

    @ViewBuilder
    private var shelfSection: some View {
        Section("图源书架") {
            if shelfEntries.isEmpty {
                Text("在漫画详情页点「加入书架」，就会出现在这里。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                // 横向滚动一排封面卡：书架是「继续看」的入口，
                // 不该把下面的图源列表挤到屏幕外。
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(shelfEntries) { entry in
                            shelfCard(for: entry)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
            }
        }
    }

    /// 书架卡片点进详情页续读：只传 key/title/cover 构造占位漫画，
    /// 详情和章节由详情页自己拉。源已被卸载时卡片保留但不可点 ——
    /// 直接消失会让用户以为书丢了，标明原因更诚实。
    @ViewBuilder
    private func shelfCard(for entry: AidokuShelfEntry) -> some View {
        let source = store.installed.first { $0.id == entry.sourceID }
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
                AidokuShelfCard(entry: entry, sourceInstalled: true)
            }
            .buttonStyle(.plain)
        } else {
            AidokuShelfCard(entry: entry, sourceInstalled: false)
                .opacity(0.55)
        }
    }

    @ViewBuilder
    private var sourcesSection: some View {
        Section("已安装图源") {
            if store.installed.isEmpty {
                NavigationLink {
                    AidokuCatalogView().hidesRootBar()
                } label: {
                    Label("添加社区图源", systemImage: "plus.circle")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            } else {
                ForEach(store.installed) { source in
                    NavigationLink {
                        AidokuSourceBrowseView(source: source).hidesRootBar()
                    } label: {
                        sourceRow(source)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            store.remove(sourceID: source.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private func sourceRow(_ source: InstalledAidokuSource) -> some View {
        HStack(spacing: 12) {
            AidokuSourceIconView(source: source, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.name)
                    .lineLimit(1)
                Text("v\(source.version) · \(source.id)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .frame(minHeight: 56)
        // 整行可点：只靠文字和图标的命中区，行尾空白点了没反应
        .contentShape(Rectangle())
    }
}

// MARK: - 书架卡片

/// 书架横排里的一张卡：封面 + 标题 + 读到哪章。
/// runner 在卡片出现时解析一次并缓存到 @State ——
/// 不要在 body 里反复调 `store.runner(for:)`，那可能每次都新建 WASM 实例。
private struct AidokuShelfCard: View {
    let entry: AidokuShelfEntry
    let sourceInstalled: Bool

    @State private var runner: AidokuSourceRunner?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AsyncCoverView(runner: runner, cover: entry.cover)
                .frame(width: 104)
            Text(entry.title)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundColor(.primary)
                // 固定两行高，横排卡片的标题/进度行才对得齐
                .frame(width: 104, height: 32, alignment: .topLeading)
            Text(progressText)
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 104, alignment: .leading)
        }
        .contentShape(Rectangle())
        .task(id: entry.sourceID) {
            // 源已卸载时 runner(for:) 会抛错，封面退回占位图即可
            runner = try? AidokuSourceStore.shared.runner(for: entry.sourceID)
        }
    }

    private var progressText: String {
        if !sourceInstalled { return "图源已卸载" }
        guard let chapterTitle = entry.chapterTitle, !chapterTitle.isEmpty else {
            return "还没开始读"
        }
        if entry.page > 0 {
            return "读到 \(chapterTitle) · 第\(entry.page + 1)页"
        }
        return "读到 \(chapterTitle)"
    }
}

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
