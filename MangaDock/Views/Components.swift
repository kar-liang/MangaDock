import SwiftUI

struct ItemRow: View {
    let item: WebDAVItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.system(size: 17))
                .foregroundColor(iconColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName)
                    .lineLimit(1)
                if !item.isDirectory {
                    Text(sizeText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()
        }
    }

    private var iconName: String {
        if item.isDirectory { return "folder.fill" }
        if item.isArchive { return "book.closed.fill" }
        if item.isPDF { return "doc.richtext.fill" }
        if item.isImage { return "photo" }
        return "doc"
    }

    private var iconColor: Color {
        if item.isDirectory { return .accentColor }
        if item.isArchive { return .orange }
        if item.isPDF { return .red }
        return .secondary
    }

    private var sizeText: String {
        guard item.size > 0 else { return "" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: item.size)
    }
}

enum ItemTile {
    /// Directories navigate; archives, PDFs and image folders open the reader.
    static func target(for item: WebDAVItem) -> NavTarget? {
        if item.isDirectory { return .folder(item) }
        if item.isArchive || item.isPDF { return .comic(item) }
        return nil
    }
}

/// Context-menu entry that adds/removes an item from the bookshelf.
struct ShelfMenu: View {
    let item: WebDAVItem
    /// 「清除所有阅读记录」的确认弹窗要挂在 CoverBox 上 ——
    /// contextMenu 里的视图在菜单关闭后就没法再弹 dialog 了。
    var onClearHistory: (() -> Void)? = nil

    private var onShelf: Bool {
        ShelfStore.shared.contains(item)
    }

    var body: some View {
        Button {
            ShelfStore.shared.toggle(item)
        } label: {
            Label(onShelf ? "移出书架" : "加入书架",
                  systemImage: onShelf ? "minus.circle" : "plus.circle")
        }

        Button {
            PrivacyStore.shared.hide(item)
        } label: {
            Label("隐藏进隐私空间", systemImage: "lock")
        }

        if let onClearHistory {
            Button(role: .destructive) {
                onClearHistory()
            } label: {
                Label("清除所有阅读记录", systemImage: "clock.arrow.circlepath")
            }
        }
    }
}

struct LibraryNavigationModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.navigationDestination(for: NavTarget.self) { target in
            switch target {
            case .account(let account):
                AccountBrowserView(account: account).hidesRootBar()
            case .folder(let item):
                BrowserView(folder: item).hidesRootBar()
            case .series(let item):
                SeriesView(folder: item).hidesRootBar()
            case .comic(let item):
                ReaderView(item: item).hidesRootBar()
            case .privateShelf:
                PrivateShelfView().hidesRootBar()
            case .localLibrary:
                LocalLibraryView().hidesRootBar()
            }
        }
    }
}

// MARK: - Root bar hiding

/// 推到二级页面时把标签栏收起来。
///
/// 不用 `.toolbar(.hidden, for: .tabBar)`：pop 回根页时系统要等转场
/// 结束才把底栏放出来，中间有一瞬间是消失的、然后瞬间蹦出
/// （Yuan 2026-12-31 两次录屏）。根页声明 `.toolbar(.visible)` 又会
/// 压过子页的 `.hidden` 变常驻（3.77 真机证伪）。
/// 改自己管 UITabBar.isHidden：子页出现时隐藏计数，根页出现时
/// 立刻显示（onAppear 在 pop 转场一开始触发），回到书架/资源库
/// 底栏全程都在。leave() 的延迟显示是切 Tab 等场景的兜底。
struct RootBarHidingModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear { TabBarVisibility.enter() }
            .onDisappear { TabBarVisibility.leave() }
    }
}

enum TabBarVisibility {
    private static var depth = 0

    static func enter() {
        depth += 1
        setHidden(true)
    }

    static func leave() {
        depth = max(0, depth - 1)
        guard depth == 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if depth == 0 { setHidden(false) }
        }
    }

    /// 根页出现时立刻显示。子页 onDisappear 要等 pop 转场结束才触发，
    /// 只靠 leave() 底栏还是晚一拍（3.78 真机证伪，和 3.76 一样）；
    /// 根页 onAppear 在转场一开始就触发，底栏跟着页面一起回来。
    /// 切 Tab 到根页时也会触发，显示是对的；计数不清零，
    /// 回原 Tab 时子页 onAppear 会重新隐藏。
    static func rootAppeared() {
        setHidden(false)
    }

    /// 根页消失：侧滑返回中途取消时根页先出现后消失，此时子页
    /// 还在栈上（计数 > 0），把底栏重新藏回去。
    static func rootDisappeared() {
        if depth > 0 { setHidden(true) }
    }

    private static func setHidden(_ hidden: Bool) {
        guard let tabBar = findTabBar(), tabBar.isHidden != hidden else { return }
        tabBar.isHidden = hidden
    }

    private static func findTabBar() -> UITabBar? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows where !window.isHidden {
                if let bar = search(window) { return bar }
            }
        }
        return nil
    }

    private static func search(_ view: UIView) -> UITabBar? {
        if let bar = view as? UITabBar { return bar }
        for sub in view.subviews {
            if let bar = search(sub) { return bar }
        }
        return nil
    }
}

extension View {
    /// 一级页面用不到；凡是通过 `navigationDestination` 推出来的页面都套上。
    func hidesRootBar() -> some View { modifier(RootBarHidingModifier()) }
}

extension View {
    func libraryNavigation() -> some View {
        modifier(LibraryNavigationModifier())
    }
}

struct ErrorStateView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 30))
                .foregroundColor(.orange)
            Text(message)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button("重试", action: retry)
                .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }
}

// MARK: - Liquid Glass helper

extension View {
    /// 阅读器悬浮工具条用的玻璃面板。底栏已经换回系统 TabView，不需要自绘玻璃了。
    @ViewBuilder
    func glassPanel(cornerRadius: CGFloat = 20) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular,
                             in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            self.background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}
