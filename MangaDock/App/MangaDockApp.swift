import SwiftUI
import UIKit

@main
struct MangaDockApp: App {
    @StateObject private var store = AppStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
        }
        .onChange(of: scenePhase) { _, phase in
            // 进后台就算这一轮正常收尾。崩溃 / 被系统回收时走不到这里，
            // 标记会留到下次启动，用来判断「上次是不是异常退出」。
            if phase == .background {
                AppLog.markSessionClean()
            }
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var coverStore = CoverStore.shared
    @AppStorage("mangadock.appearance") private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage("mangadock.theme") private var themeRaw = AppTheme.system.rawValue
    /// 多地址探测是否完成（单地址几乎无感，多地址会短暂探测）。
    @State private var probed = false

    private var scheme: ColorScheme? {
        switch AppearanceMode(rawValue: appearanceRaw) ?? .system {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    @ObservedObject private var absAccounts = ABSAccountStore.shared

    @AppStorage("mangadock.firstrun.skipped") private var firstrunSkipped = false
    @ObservedObject private var aidokuStore = AidokuSourceStore.shared

    /// 漫画、听书任一配好，或跳过引导用图源，就进主界面
    /// （只用 ABS / 只用图源的用户不该卡在首次引导）。
    private var isConfigured: Bool {
        store.isConfigured || absAccounts.isConfigured || firstrunSkipped
            || !aidokuStore.installed.isEmpty || !aidokuStore.shelf.isEmpty
    }

    var body: some View {
        Group {
            if isConfigured {
                if probed || !store.isConfigured {
                    RootTabView()
                } else {
                    LaunchSplashView()
                }
            } else {
                FirstRunView()
            }
        }
        .environment(ListenPlayerEngine.shared)
        .environment(ListenPlayerEngine.shared.settings)
        // 封面加载中：加载圈 overlay 挂在书架上，封面加载完才消失。
        // 否则探测+同步结束加载圈就没了，封面还是灰块，中间无反馈。
        .overlay {
            if store.isConfigured && probed && coverStore.pendingLoads > 0 {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.opacity(0.25))
            }
        }
        .preferredColorScheme(scheme)
        .tint(AppTheme(rawValue: themeRaw)?.tint)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            diag("mem", "收到内存警告 · mem=\(AppLog.memoryFootprint())", level: .warn)
        }
        .task {
            AppLog.startUp()
            AppLog.markSessionStart()
            await store.probeServers()
            // 只等探测，不等同步 —— 同步走网络，外网慢的时候会把启动页
            // 拖成几秒的黑屏。书架本身有本地缓存，先用旧的完全没问题。
            probed = true
            await store.pullSync()
            // 更新检查放最后且不阻塞：6 小时节流、失败静默，
            // 有新版只在设置页「检查更新」那行标一下。
            await Updater.shared.checkSilentlyIfStale()
        }
    }
}
