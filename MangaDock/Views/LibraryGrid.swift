import PhotosUI
import SwiftUI
import UIKit

enum CoverShelfAction: Equatable {
    case none
    case toggle
}

/// One extra long-press action injected by the hosting screen (e.g. the
/// private shelf's restore/delete). Kept value-erased so `CoverBox` can pass
/// it around without generic `@ViewBuilder` plumbing.
struct CoverMenuItem: Identifiable {
    let id = UUID()
    let title: String
    let systemImage: String
    var destructive = false
    let action: () -> Void
}

/// Image-only cover box (2:3). Used by the grid and by list rows.
/// Long-press to swap in your own cover from the photo library.
///
/// The long-press menu is built from an explicit `extraMenu` list (prepended
/// before the cover actions). We build ONE menu here instead of nesting
/// `.contextMenu` modifiers: SwiftUI keeps only the outermost contextMenu and
/// silently drops inner ones, which is why the private-shelf restore/delete
/// buttons vanished when we attached them around `CoverTile`.
struct CoverBox: View {
    let item: WebDAVItem
    var width: CGFloat? = nil
    var shelfAction: CoverShelfAction = .none
    /// 新话数（书架检查发现章节变多时 >0），封面右上角挂「新 N」角标。
    var newChapterCount: Int = 0
    /// Actions shown at the top of the long-press menu (e.g. restore / delete
    /// in the private shelf).
    var extraMenu: [CoverMenuItem] = []

    @EnvironmentObject private var store: AppStore
    @State private var image: UIImage?
    @State private var attempted = false
    @State private var showPhotoPicker = false
    @State private var showBangumiPicker = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var confirmClearHistory = false

    var body: some View {
        Color.clear
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .frame(width: width)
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
            .overlay(alignment: .topTrailing) {
                if newChapterCount > 0 {
                    Text("新 \(newChapterCount)")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange, in: Capsule())
                        .padding(6)
                        .accessibilityLabel("有 \(newChapterCount) 话新更新")
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contextMenu { coverMenu }
            .photosPicker(isPresented: $showPhotoPicker,
                          selection: $pickedPhoto,
                          matching: .images)
            .sheet(isPresented: $showBangumiPicker) {
                // 自动匹配不上时手动挑条目，挑完直接换封面
                BangumiLinkView(seriesName: item.displayName) { picked in
                    BangumiClient.shared.link(
                        seriesURL: item.url.absoluteString,
                        subjectID: picked.id)
                    Task { _ = await CoverStore.shared.applyBangumiCover(for: item) }
                }
            }
            .confirmationDialog("清除所有阅读记录？",
                                isPresented: $confirmClearHistory,
                                titleVisibility: .visible) {
                Button("清除", role: .destructive) {
                    store.clearRecent()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("所有书的阅读进度会被清空，「继续阅读」也会消失。已读标记不受影响。")
            }
            .onChange(of: pickedPhoto) { newValue in
                guard let newValue else { return }
                Task { await applyCustomCover(newValue) }
            }
            .task(id: item.id) {
                await loadCover()
            }
            .onReceive(NotificationCenter.default.publisher(for: .coversDidChange)) { _ in
                // A cover was added, removed, or pulled from another device.
                // Pick it up from memory first, otherwise re-read from disk.
                if let fresh = CoverStore.shared.image(for: item) {
                    image = fresh
                } else {
                    image = nil
                    attempted = false
                    Task { await loadCover() }
                }
            }
    }

    @ViewBuilder
    private var coverMenu: some View {
        ForEach(extraMenu.indices, id: \.self) { index in
            let entry = extraMenu[index]
            Button(role: entry.destructive ? .destructive : nil) {
                entry.action()
            } label: {
                Label(entry.title, systemImage: entry.systemImage)
            }
        }

        if shelfAction == .toggle {
            ShelfMenu(item: item) { confirmClearHistory = true }
        }

        Button {
            showPhotoPicker = true
        } label: {
            Label("设置自定义封面", systemImage: "photo.on.rectangle")
        }

        if BangumiClient.shared.isEnabled {
            Button {
                Task {
                    // 匹配不上条目就弹手动关联，挑完自动换封面
                    let applied = await CoverStore.shared
                        .applyBangumiCover(for: item)
                    if !applied { showBangumiPicker = true }
                }
            } label: {
                Label("使用 Bangumi 封面", systemImage: "sparkles")
            }
        }

        if CoverStore.shared.hasCustomCover(for: item) {
            Button(role: .destructive) {
                CoverStore.shared.removeCustomCover(for: item)
                image = nil
                attempted = false
                Task { await loadCover() }
            } label: {
                Label("恢复默认封面", systemImage: "arrow.counterclockwise")
            }
        }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.24), Color(white: 0.13)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 6) {
                Image(systemName: iconName)
                    .font(.system(size: width == nil ? 26 : 16, weight: .light))
                    .foregroundColor(.white.opacity(0.55))
                if width == nil {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.45))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 6)
                }
            }
        }
    }

    private var iconName: String {
        if item.isDirectory { return "folder" }
        if item.isArchive { return "book.closed" }
        if item.isPDF { return "doc.richtext" }
        if item.isImage { return "photo" }
        return "doc"
    }

    private var subtitle: String {
        if item.isDirectory { return "文件夹" }
        guard item.size > 0 else { return "" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: item.size)
    }

    private func loadCover() async {
        if let cached = CoverStore.shared.image(for: item) {
            image = cached
            return
        }
        guard !attempted, let client = store.client(for: item.url) else { return }
        attempted = true
        await CoverStore.shared.load(item, client: client)
        image = CoverStore.shared.image(for: item)
    }

    private func applyCustomCover(_ pick: PhotosPickerItem) async {
        defer { pickedPhoto = nil }
        guard let data = try? await pick.loadTransferable(type: Data.self),
              let picked = UIImage(data: data),
              let prepared = CoverStore.shared.setCustomCover(picked, for: item) else { return }
        image = prepared
    }
}

/// Grid cell: cover + title underneath.
struct CoverTile: View {
    let item: WebDAVItem
    var shelfAction: CoverShelfAction = .none
    var extraMenu: [CoverMenuItem] = []
    var newChapterCount: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverBox(item: item, shelfAction: shelfAction,
                     newChapterCount: newChapterCount, extraMenu: extraMenu)
            Text(item.displayName)
                .font(.caption)
                // 预留两行：同行格子底边对齐（同听书网格）
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
                .foregroundColor(.primary)
        }
        // 整格可点：标题右侧和行间空白不补命中形状会点不动
        .contentShape(Rectangle())
    }
}

enum LibraryGrid {
    static let columns = [GridItem(.adaptive(minimum: 104, maximum: 168), spacing: 14)]
}
