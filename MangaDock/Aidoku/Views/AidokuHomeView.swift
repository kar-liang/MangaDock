import SwiftUI
import UIKit

/// 图源 Tab 主页：已安装图源列表，右上角 ＋ 去目录页添加新源。
///
/// 加入书架/读过的图源漫画统一进主书架 Tab 的「图源漫画」分区
/// （3.45 起，Yuan 定），这里不再放独立书架区，避免两处书架
/// 让人找不到。存储仍是 AidokuSourceStore.shelf，不变。
struct AidokuHomeView: View {
    @ObservedObject private var store = AidokuSourceStore.shared

    var body: some View {
        NavigationStack {
            Group {
                if store.installed.isEmpty {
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
            sourcesSection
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
