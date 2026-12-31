import Security
import SwiftUI

/// Settings root: a menu of categories instead of one long form.
///
/// Everything that used to live in a single screen is now one level down, so
/// the first thing you see is the eight things you might want — not 40 rows.
struct SettingsHomeView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var downloads = DownloadStore.shared
    @ObservedObject private var updater = Updater.shared
    @State private var showClearAll = false

    var body: some View {
        List {
            Section {
                NavigationLink {
                    ReadingSettingsView()
                } label: {
                    row(icon: "book", title: "阅读与显示", detail: nil)
                }

                NavigationLink {
                    StorageSettingsView()
                } label: {
                    row(icon: "internaldrive", title: "存储与下载", detail: downloadSummary)
                }

                NavigationLink {
                    SyncSettingsView()
                } label: {
                    row(icon: "arrow.triangle.2.circlepath", title: "多设备同步", detail: syncSummary)
                }

                NavigationLink {
                    BackupSettingsView()
                } label: {
                    row(icon: "archivebox", title: "数据备份", detail: nil)
                }

                // value-based on purpose: the private shelf pushes the reader
                // with value links, and that only composes from a value push.
                NavigationLink(value: NavTarget.privateShelf) {
                    row(icon: "lock", title: "隐私空间",
                        detail: PrivacyStore.shared.count == 0 ? "空" : "\(PrivacyStore.shared.count) 部")
                }
            } header: {
                Text("使用")
            }

            Section {
                NavigationLink {
                    LogView()
                } label: {
                    row(icon: "list.clipboard", title: "运行日志",
                        detail: "最近 3 天")
                }

                NavigationLink {
                    UpdateSettingsView()
                } label: {
                    row(icon: "info.circle", title: "关于",
                        detail: updater.hasUpdate
                            ? "有新版 \(updater.availableVersion ?? "")"
                            : AppVersion.short,
                        detailColor: updater.hasUpdate ? .orange : .secondary)
                }
            } header: {
                Text("其他")
            }

            Section {
                Button(role: .destructive) {
                    showClearAll = true
                } label: {
                    row(icon: "trash", title: "清除所有数据", detail: nil)
                }
            } footer: {
                Text("删除书架、图源、登录、缓存与全部设置，恢复到首次安装状态。")
            }
        }
        .alert("清除所有数据？", isPresented: $showClearAll) {
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) {
                Self.clearAllData()
            }
        } message: {
            Text("书架、图源、登录、缓存与全部设置都会删除，无法恢复。清除后 App 会自动退出，重新打开即可。")
        }
        .navigationTitle("设置")
        .libraryNavigation()
    }

    private var downloadSummary: String {
        downloads.records.isEmpty ? "无" : "\(downloads.records.count) 章 · \(downloads.formattedSize)"
    }

    private var syncSummary: String {
        guard SyncService.isEnabled else { return "已关闭" }
        return SyncService.lastSyncDate.map { $0.formatted(date: .omitted, time: .shortened) } ?? "从未"
    }

    private func row(icon: String, title: String, detail: String?,
                     detailColor: Color = .secondary) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundColor(.accentColor)
                .frame(width: 24)
            Text(title)
            Spacer()
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.footnote)
                    .foregroundColor(detailColor)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Reading & display

struct ReadingSettingsView: View {
    @AppStorage("mangadock.readerMode") private var defaultReaderMode = ReaderMode.paged.rawValue
    @AppStorage("mangadock.enhance") private var enhanceDefault = false
    @AppStorage("mangadock.appearance") private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage("mangadock.theme") private var themeRaw = AppTheme.system.rawValue
    @AppStorage("mangadock.defaultLayout") private var defaultLayoutRaw = LayoutMode.grid.rawValue
    @AppStorage("mangadock.tab.shelf") private var showShelfTab = true
    @AppStorage("mangadock.tab.listen") private var showListenTab = true
    @AppStorage("mangadock.tab.files") private var showFilesTab = true
    @AppStorage("mangadock.bangumi.enabled") private var bangumiEnabled = true
    @AppStorage("mangadock.bangumi.base") private var bangumiBase = ""
    @State private var bangumiTestResult: String?

    var body: some View {
        Form {
            Section {
                Picker("默认翻页方式", selection: $defaultReaderMode) {
                    ForEach(ReaderMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
            } header: {
                Text("阅读")
            } footer: {
                Text("打开漫画时默认用哪种方式：左右翻页，或者像条漫一样上下滚动。阅读器右上角的按钮可以临时切换，不改这里的默认值。")
            }

            Section {
                NavigationLink {
                    TranslationSettingsView()
                } label: {
                    Label("翻译", systemImage: "translate")
                }
            } header: {
                Text("翻译")
            } footer: {
                Text("把画面里的对话识别出来翻成中文，译文以卡片形式浮在原文位置上，原图不动。识别在手机本地跑，台词文字发到你配的大模型接口翻译（图片不上传），结果缓存下来重开直接显示。开关在阅读器顶栏的「译」按钮，按部记忆。")
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前引擎").font(.subheadline)
                    Text(ImageEnhancer.engineDescription)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Toggle("默认开启画质增强", isOn: $enhanceDefault)

                if ImageEnhancer.hasAIModel {
                    Picker("AI 超分倍数", selection: Binding(
                        get: { ImageEnhancer.aiScale.rawValue },
                        set: { ImageEnhancer.aiScale = AIEnhancer.Scale(rawValue: $0) ?? .two }
                    )) {
                        ForEach(AIEnhancer.Scale.allCases, id: \.rawValue) { scale in
                            Text(scale.title).tag(scale.rawValue)
                        }
                    }
                }
            } header: {
                Text("图像增强")
            } footer: {
                Text(ImageEnhancer.hasAIModel
                     ? "已内置 Real-ESRGAN 动漫超分模型。开启增强后：先跑 GPU 快速增强，再叠加 AI 超分重建细节，一页约需数秒。4 倍细节更丰富但更慢、更占内存。\n这两个设置是全局默认值，每本漫画在阅读器里单独调过之后，会记住那本的选择。"
                     : "增强在本地 GPU 上跑：2 倍 Lanczos 上采样 + 锐化，对低分辨率扫描件效果明显。未内置 AI 模型。")
            }

            Section {
                Picker("外观", selection: $appearanceRaw) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                HStack {
                    Circle()
                        .fill(AppTheme(rawValue: themeRaw)?.color ?? .accentColor)
                        .frame(width: 18, height: 18)
                    Picker("主题色", selection: $themeRaw) {
                        ForEach(AppTheme.allCases) { theme in
                            Text(theme.title).tag(theme.rawValue)
                        }
                    }
                }
                Picker("新目录默认视图", selection: $defaultLayoutRaw) {
                    Text("网格").tag(LayoutMode.grid.rawValue)
                    Text("列表").tag(LayoutMode.list.rawValue)
                }
            } header: {
                Text("显示")
            } footer: {
                Text("已经手动设过视图的目录会保留原来的记忆，新目录跟随「默认视图」。")
            }

            Section {
                Toggle("显示 Bangumi 元数据", isOn: $bangumiEnabled)
                TextField("接口地址（留空用官方）", text: $bangumiBase)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onChange(of: bangumiBase) { _, _ in
                        // 地址变了，旧的「没匹配上」记录作废重匹
                        BangumiClient.shared.clearNegativeMappings()
                        bangumiTestResult = nil
                    }
                Button {
                    bangumiTestResult = "测试中…"
                    Task {
                        let ok = await BangumiClient.shared.testConnection()
                        bangumiTestResult = ok
                            ? "连接正常"
                            : "连不上：检查地址格式（形如 https://域名/bgm/v0）或网络/代理"
                    }
                } label: {
                    HStack {
                        Text("测试连接")
                        Spacer()
                        if let bangumiTestResult {
                            Text(bangumiTestResult)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                Button("清除元数据缓存") {
                    BangumiClient.shared.clearCache()
                    BangumiImageCache.shared.clear()
                }
            } header: {
                Text("Bangumi 元数据")
            } footer: {
                Text("在章节列表上方显示封面、简介、评分、标签。名字对不上时会给你一个手动关联入口。\n官方地址 api.bgm.tv 在部分网络下连不通（DNS 污染），可以填自建转发地址，形如 https://你的域名/bgm/v0。")
            }

            Section {
                Toggle("书架", isOn: $showShelfTab)
                Toggle("听书", isOn: $showListenTab)
                Toggle("资源库", isOn: $showFilesTab)
            } header: {
                Text("底栏标签")
            } footer: {
                Text("关掉的标签会从底栏消失，数据不会删。设置页始终显示，免得把自己锁在外面。听书标签要在资源库里添加 Audiobookshelf 服务器后才会出现。")
            }

            Section {
                Toggle("预加载下一章", isOn: Binding(
                    get: { ListenPlayerEngine.shared.settings.preloadNext },
                    set: { ListenPlayerEngine.shared.settings.setPreloadNext($0) }))
            } header: {
                Text("听书")
            } footer: {
                Text("多文件有声书播放时提前准备下一章的文件，切章不用等网络。")
            }
        }
        .navigationTitle("阅读与显示")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Storage & downloads

struct StorageSettingsView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var downloads = DownloadStore.shared
    @ObservedObject private var reads = ReadStateStore.shared
    @ObservedObject private var aidokuDownloads =
        AidokuDownloadStore.shared

    @State private var cacheSize = ""
    @State private var confirmClearCache = false

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("缓存占用")
                    Spacer()
                    Text(cacheSize.isEmpty ? "计算中…" : cacheSize).foregroundColor(.secondary)
                }
                Button("清除漫画缓存", role: .destructive) {
                    confirmClearCache = true
                }
            } header: {
                Text("缓存")
            } footer: {
                Text("缓存的是下载过的 CBZ、看过的散图和自动生成的封面，清掉不影响服务器上的文件。你自己设置的自定义封面不算缓存，不会被清掉。")
            }

            Section {
                HStack {
                    Text("已下载章节")
                    Spacer()
                    Text(downloads.records.isEmpty
                         ? "无"
                         : "\(downloads.records.count) 章 · \(downloads.formattedSize)")
                        .foregroundColor(.secondary)
                }
                if downloads.isBusy {
                    Button("取消正在进行的下载", role: .destructive) {
                        downloads.cancelAll()
                    }
                }
                Button("删除所有下载", role: .destructive) {
                    downloads.removeAll()
                }
                .disabled(downloads.records.isEmpty)
                NavigationLink {
                    AidokuDownloadsView()
                } label: {
                    HStack {
                        Text("图源已下载章节")
                        Spacer()
                        Text(aidokuDownloads.records.isEmpty
                             ? "无"
                             : "\(aidokuDownloads.records.count) 章 · \(ByteCountFormatter.string(fromByteCount: aidokuDownloads.totalBytes, countStyle: .file))")
                            .foregroundColor(.secondary)
                    }
                }
                Button("重置图源验证状态", role: .destructive) {
                    Task {
                        for source in AidokuSourceStore.shared.installed {
                            await AidokuWebViewBridge
                                .resetDataStore(sourceID: source.id)
                            AidokuHostDefaults(sourceID: source.id)
                                .setValue(nil, forKey: "host.manualCookies")
                        }
                    }
                }
                Button("删除所有图源下载", role: .destructive) {
                    aidokuDownloads.removeAll()
                }
                .disabled(aidokuDownloads.records.isEmpty)
            } header: {
                Text("离线下载")
            } footer: {
                Text("在章节列表右上角可以下载整本，左滑单个章节可以只下一章。下载的内容固定在手机上，没网也能看，不占 iCloud 备份空间。")
            }

            Section {
                Button("清空阅读记录", role: .destructive) {
                    store.clearRecent()
                }
                Button("清空已读标记") {
                    ReadStateStore.shared.clearAll()
                }
                .disabled(reads.marks.isEmpty)
            } header: {
                Text("阅读记录")
            } footer: {
                Text("清空阅读记录会同时清掉「继续阅读」的进度；已读标记是按章节单独记的，清空后回到「读到最后一页才算已读」的自动判断。")
            }
        }
        .navigationTitle("存储与下载")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshCacheSize() }
        .confirmationDialog("清除漫画缓存？", isPresented: $confirmClearCache, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                CacheManager.clear()
                CoverStore.shared.clearMemory()
                BangumiImageCache.shared.clear()
                FolderLoader.clearDiskCache()
                refreshCacheSize()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会清掉缓存和解压出来的图片，下次打开需要重新下载。你设置的自定义封面会保留。")
        }
    }

    private func refreshCacheSize() {
        cacheSize = CacheManager.formattedSize()
    }
}

// MARK: - Sync

struct SyncSettingsView: View {
    @EnvironmentObject private var store: AppStore
    @AppStorage("mangadock.syncEnabled") private var syncEnabled = true
    /// 同步文件放在 WebDAV 的哪个目录（留空 = 根目录）。和 Android 用同一个键名。
    @AppStorage("mangadock.sync.folder") private var syncFolder = ""

    @State private var syncMessage: String?
    @State private var syncBusy: SyncAction?
    @State private var confirmDownload = false

    private enum SyncAction: Equatable {
        case upload
        case download
    }

    var body: some View {
        Form {
            Section {
                Toggle("启用自动同步", isOn: $syncEnabled)

                HStack {
                    Text("同步目录")
                    TextField("留空 = 服务器根目录", text: $syncFolder)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                HStack {
                    Text("上次同步")
                    Spacer()
                    Text(SyncService.lastSyncDate.map { $0.formatted(date: .omitted, time: .shortened) } ?? "从未")
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("自动同步")
            } footer: {
                Text("打开后，阅读进度、书架、设置会在变化后自动同步到服务器，最后写入的为准。同步目录填相对 WebDAV 根的路径（例：Document/同步），留空就是根目录；目录会尝试自动创建，建不出来（有些 NAS 不开放 MKCOL）就先在 WebDAV 里手工建一个。Android 端填同一个目录就能共用一份数据。")
            }

            Section {
                Button {
                    Task { await runSync(.upload) }
                } label: {
                    HStack {
                        Label("上传同步", systemImage: "arrow.up.to.line")
                        Spacer()
                        if syncBusy == .upload { ProgressView() }
                    }
                }
                .disabled(syncBusy != nil)

                Button {
                    confirmDownload = true
                } label: {
                    HStack {
                        Label("下载同步", systemImage: "arrow.down.to.line")
                        Spacer()
                        if syncBusy == .download { ProgressView() }
                    }
                }
                .disabled(syncBusy != nil)

                if let syncMessage {
                    Text(syncMessage)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("手动同步")
            } footer: {
                Text("进度、书架、设置存到服务器上的隐藏文件（.mangadock-sync.json），你自己设置的封面单独存在 .mangadock-covers 目录。「上传同步」用本机覆盖云端，「下载同步」用云端覆盖本机。密码不会同步，每台设备自己填。")
            }
        }
        .navigationTitle("多设备同步")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("用云端数据覆盖这台设备？",
                            isPresented: $confirmDownload,
                            titleVisibility: .visible) {
            Button("下载并覆盖本机", role: .destructive) {
                Task { await runSync(.download) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本机的书架、阅读进度和阅读设置会被服务器上的版本替换。")
        }
    }

    private func runSync(_ action: SyncAction) async {
        syncBusy = action
        syncMessage = nil
        switch action {
        case .upload:
            syncMessage = await store.uploadSync()
        case .download:
            syncMessage = await store.downloadSync()
        }
        syncBusy = nil
    }
}

// MARK: - About



/// Single source of truth for the version string, read from the bundle so the
/// label can never desync from the actual build.
enum AppVersion {
    static var short: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
    }

    static var full: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
        return "\(short) (\(build))"
    }
}


extension SettingsHomeView {
    /// 清除全部本地数据：偏好、沙盒文件、Keychain。
    static func clearAllData() {
        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(
                forName: bundleID)
        }
        let fm = FileManager.default
        for dir in [FileManager.SearchPathDirectory.applicationSupportDirectory,
                    .documentDirectory, .cachesDirectory] {
            guard let url = fm.urls(for: dir, in: .userDomainMask).first,
                  let items = try? fm.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil)
            else { continue }
            for item in items {
                try? fm.removeItem(at: item)
            }
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
        ]
        SecItemDelete(query as CFDictionary)
        AppLog.info(.app, "已清除所有数据")
        // 内存里的 store 还持有旧数据，退出进程防回写。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            exit(0)
        }
    }
}


/// 图源下载逐章管理：CBZ 在文件 App「图源下载」文件夹。
struct AidokuDownloadsView: View {
    @ObservedObject private var downloads = AidokuDownloadStore.shared

    var body: some View {
        List {
            ForEach(downloads.records) { record in
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.title).font(.body)
                    Text("\(record.pages) 页 · \(ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file))")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .swipeActions {
                    Button(role: .destructive) {
                        downloads.delete(record: record)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        }
        .overlay {
            if downloads.records.isEmpty {
                Text("还没有图源下载")
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("图源下载")
    }
}
