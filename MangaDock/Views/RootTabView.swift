import SwiftUI

enum RootTab: Hashable {
    case shelf, listen, files, sources, settings
}

/// 底栏用系统 `TabView` —— 液态玻璃、长按气泡、滑动过渡、推页隐藏全由系统负责。
///
/// 曾经自绘过一版「左胶囊 + 右侧独立 ➕」的分裂布局，能做到但代价太大：
/// 系统的动效全部要手工模仿，而且永远差一截（长按气泡的折射是私有的）。
/// 后来逆向 LCSign 才发现那种分离是 `Tab(role: .search)` 的原生行为，
/// 但 `.search` 点下去会变成搜索栏，`.prominent`（纯分离）又要 iOS 27 SDK。
///
/// 「添加服务器」也不再占底栏的标签位 —— 一辈子只用一两次的入口不值得占常驻位置，
/// 现在收进「资源库」页右上角的 ＋（v2.5 起这个页签从「文件」改名「资源库」，
/// 页面本身也从目录平铺改成一排服务器卡片）。
struct RootTabView: View {
    @AppStorage("mangadock.tab.shelf") private var showShelf = true
    @AppStorage("mangadock.tab.files") private var showFiles = true
    @AppStorage("mangadock.tab.listen") private var showListen = true
    @AppStorage("mangadock.tab.sources") private var showSources = true
    @ObservedObject private var absAccounts = ABSAccountStore.shared
    @Environment(ListenPlayerEngine.self) private var listenEngine

    /// Explicit selection, so the tab bar stays put across rebuilds.
    @State private var selection: RootTab = .shelf
    @State private var showPlayer = false
    @Namespace private var playerNamespace

    private static let artworkTransitionID = "listenArtwork"

    /// 听书 Tab 只在配好 ABS 账号后出现（设置里可关）。
    private var listenVisible: Bool {
        showListen && absAccounts.isConfigured
    }

    private var visibleTabs: [RootTab] {
        var tabs: [RootTab] = []
        if showShelf { tabs.append(.shelf) }
        if listenVisible { tabs.append(.listen) }
        if showFiles { tabs.append(.files) }
        if showSources { tabs.append(.sources) }
        tabs.append(.settings)
        return tabs
    }

    var body: some View {
        TabView(selection: $selection) {
            if showShelf {
                Tab("书架", systemImage: "books.vertical.fill", value: RootTab.shelf) {
                    ShelfView()
                }
            }
            if listenVisible {
                Tab("听书", systemImage: "headphones", value: RootTab.listen) {
                    ListenHomeView(accountStore: absAccounts,
                                   onGoToLibrary: { selection = .files },
                                   onOpenPlayer: { showPlayer = true })
                }
            }
            if showFiles {
                Tab("资源库", systemImage: "square.stack.3d.up.fill", value: RootTab.files) {
                    // 听书标签不可见时传 nil，资源库那边退回弹提示
                    ResourceLibraryView(onGoToListen: listenVisible
                                        ? { selection = .listen } : nil)
                }
            }
            if showSources {
                Tab("图源", systemImage: "globe", value: RootTab.sources) {
                    AidokuHomeView()
                }
            }
            Tab("设置", systemImage: "gearshape.fill", value: RootTab.settings) {
                NavigationStack {
                    SettingsHomeView()
                }
            }
        }
        .modifier(ListenAccessoryModifier(
            showPlayer: $showPlayer,
            selection: selection,
            artworkTransitionID: Self.artworkTransitionID,
            namespace: playerNamespace))
        .fullScreenCover(isPresented: $showPlayer) {
            ListenPlayerView(
                artworkTransitionID: Self.artworkTransitionID,
                artworkTransitionNamespace: playerNamespace)
                .navigationTransition(.zoom(
                    sourceID: Self.artworkTransitionID, in: playerNamespace))
        }
        .onChange(of: showShelf) { _ in ensureSelectionVisible() }
        .onChange(of: showFiles) { _ in ensureSelectionVisible() }
        .onChange(of: listenVisible) { _ in ensureSelectionVisible() }
        .onChange(of: showSources) { _ in ensureSelectionVisible() }
        .onAppear {
            ensureSelectionVisible()
            listenEngine.restoreLastSession()
        }
    }

    private func ensureSelectionVisible() {
        if !visibleTabs.contains(selection) {
            selection = visibleTabs.first ?? .settings
        }
    }
}

/// 迷你播放条挂载：iOS 26 用系统 tabViewBottomAccessory（液态玻璃
/// 底栏配件），老系统退回 safeAreaInset 胶囊。部署目标 iOS 18，
/// tabViewBottomAccessory 是 iOS 26 API，必须分开写。
private struct ListenAccessoryModifier: ViewModifier {
    @Binding var showPlayer: Bool
    let selection: RootTab
    let artworkTransitionID: String
    let namespace: Namespace.ID
    @Environment(ListenPlayerEngine.self) private var listenEngine

    @ViewBuilder
    func body(content: Content) -> some View {
        // 没书时整个配件都不挂：iOS 26 的 tabViewBottomAccessory 内容为空
        // 也会留一条空玻璃条（3.7 真机截图实证），必须按 hasBook 挂载。
        // 只在听书 Tab 显示（Yuan 2026-12-15 定）：配件不随 tabBar
        // 隐藏而消失，挂在全局会压到漫画阅读页上
        if listenEngine.hasBook && selection == .listen {
            if #available(iOS 26.0, *) {
                content.tabViewBottomAccessory {
                    miniPlayer
                }
            } else {
                content.safeAreaInset(edge: .bottom) {
                    miniPlayer
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                }
            }
        } else {
            content
        }
    }

    private var miniPlayer: some View {
        ListenMiniPlayerView(
            onOpen: { showPlayer = true },
            artworkTransitionID: artworkTransitionID,
            artworkTransitionNamespace: namespace)
    }
}
