import SwiftUI

/// 资源库：一台服务器一张卡。
///
/// 从「文件」页改过来的。以前是把当前源的目录直接平铺在这个页面上，多源靠顶部分段控件切；
/// 源一多就切不过来，也看不出「我到底加了几台服务器」。现在页面只负责「有哪些资源」，
/// 点卡片才进到那台服务器自己的浏览页（`AccountBrowserView`）。
struct ResourceLibraryView: View {
    /// 点听书服务器卡后跳到听书 Tab。听书标签被关掉时由 RootTabView
    /// 传 nil，这里退回弹提示告诉用户去哪打开（Yuan 2026-12-21 定：
    /// 点有声书服务器直接跳听书页，不要只弹一句提示）
    var onGoToListen: (() -> Void)? = nil

    @EnvironmentObject private var store: AppStore
    @ObservedObject private var statusStore = ServerStatusStore.shared
    @ObservedObject private var absAccounts = ABSAccountStore.shared
    @ObservedObject private var absStatusStore = ABSStatusStore.shared
    @ObservedObject private var aidokuStore = AidokuSourceStore.shared

    @State private var query = ""
    @State private var path: [NavTarget] = []
    /// 弹哪个表单。**两个 sheet 修饰符挂在同一个 View 上时只会有最后一个生效**，
    /// 所以「新增」和「编辑」合并成一个 enum 状态。
    @State private var sheet: SheetTarget?
    /// 新增保存成功后要直达的账号，等 sheet 收起再推页
    @State private var pendingOpenID: String?
    /// 新增听书服务器保存成功后，等 sheet 收起再跳听书 Tab
    @State private var pendingGoToListen = false
    /// 等待确认删除的账号
    @State private var pendingDelete: AppStore.AccountRef?
    @State private var pendingDeleteABS: ABSAccountStore.Account?
    @State private var toast: String?
    @State private var showAidokuCatalog = false

    private enum SheetTarget: Identifiable {
        case add(ServerKind)
        case edit(AppStore.AccountRef)
        case addABS
        case editABS(ABSAccountStore.Account)

        var id: String {
            switch self {
            case .add(let kind): return "add-\(kind.rawValue)"
            case .edit(let account): return "edit-\(account.id)"
            case .addABS: return "add-abs"
            case .editABS(let account): return "edit-abs-\(account.id)"
            }
        }
    }

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var all: [AppStore.AccountRef] { store.allAccounts }

    private var filtered: [AppStore.AccountRef] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { account in
            account.title.localizedCaseInsensitiveContains(q)
                || account.profile.urls.localizedCaseInsensitiveContains(q)
                || account.profile.note.localizedCaseInsensitiveContains(q)
                || account.kind.title.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if all.isEmpty && absAccounts.accounts.isEmpty
                        && aidokuStore.installed.isEmpty {
                        emptyState
                    } else if all.isEmpty {
                        Text("还没有漫画服务器，点右上角 ＋ 添加 WebDAV 或 Komga。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    } else if filtered.isEmpty {
                        Text("没有匹配的资源")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    } else {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(filtered) { account in
                                NavigationLink(value: NavTarget.account(account)) {
                                    ResourceCard(account: account,
                                                 status: statusStore.status(for: account.id),
                                                 probing: statusStore.probing.contains(account.id),
                                                 isCurrent: isCurrent(account))
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        sheet = .edit(account)
                                    } label: {
                                        Label("编辑", systemImage: "pencil")
                                    }
                                    Button {
                                        store.activate(account)
                                        showToast("已切到「\(account.title)」")
                                    } label: {
                                        Label("设为当前", systemImage: "checkmark.circle")
                                    }
                                    Button(role: .destructive) {
                                        pendingDelete = account
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }

                    absSection
                        .padding(.top, 8)

                    aidokuSection
                        .padding(.top, 8)

                    localCard
                        .padding(.top, 4)
                }
                .padding(16)
            }
            .navigationTitle("资源库")
            .onAppear { TabBarVisibility.rootAppeared() }
            .onDisappear { TabBarVisibility.rootDisappeared() }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "搜索")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        ForEach(ServerKind.allCases) { kind in
                            Button {
                                sheet = .add(kind)
                            } label: {
                                Label(kind.title, systemImage: kind.icon)
                            }
                        }
                        Button {
                            sheet = .addABS
                        } label: {
                            Label("Audiobookshelf（听书）", systemImage: "headphones")
                        }
                        Button {
                            showAidokuCatalog = true
                        } label: {
                            Label("图源（社区漫画源）", systemImage: "globe")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("添加服务器")
                }
            }
            .refreshable {
                await statusStore.probe(accounts: all, store: store, force: true)
                await absStatusStore.probe(accounts: absAccounts.accounts, force: true)
            }
            .background {
                NavigationLink(isActive: $showAidokuCatalog) {
                    AidokuCatalogView().hidesRootBar()
                } label: { EmptyView() }
                .hidden()
            }
            .libraryNavigation()
            .overlay(alignment: .top) { toastView }
            .sheet(item: $sheet, onDismiss: sheetDismissed) { target in
                switch target {
                case .add(let kind):
                    AddServerView(kind: kind) { id in
                        pendingOpenID = id
                    }
                case .edit(let account):
                    AddServerView(kind: account.kind, editing: account) { id in
                        statusStore.resetAfterEdit(id)
                    }
                case .addABS:
                    ABSAccountFormView { id in
                        absAccounts.setActive(id)
                        pendingGoToListen = true
                    }
                case .editABS(let account):
                    ABSAccountFormView(editing: account) { _ in
                        Task { await absStatusStore.probe(accounts: absAccounts.accounts, force: true) }
                    }
                }
            }
            .confirmationDialog(
                "删除「\(pendingDelete?.title ?? "")」？",
                isPresented: Binding(get: { pendingDelete != nil },
                                     set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("删除", role: .destructive) {
                    if let account = pendingDelete {
                        if !store.removeAccount(id: account.id, kind: account.kind) {
                            showToast("至少要留一台服务器")
                        } else {
                            statusStore.forget(account.id)
                            showToast("已删除「\(account.title)」")
                        }
                    }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("只删配置和密码，服务器上的漫画文件不受影响。")
            }
            .confirmationDialog(
                "删除「\(pendingDeleteABS?.title ?? "")」？",
                isPresented: Binding(get: { pendingDeleteABS != nil },
                                     set: { if !$0 { pendingDeleteABS = nil } }),
                titleVisibility: .visible
            ) {
                Button("删除", role: .destructive) {
                    if let account = pendingDeleteABS {
                        if ListenPlayerEngine.shared.currentAccountId == account.id {
                            ListenPlayerEngine.shared.stop()
                        }
                        absAccounts.removeAccount(account.id)
                        absStatusStore.forget(account.id)
                        showToast("已删除「\(account.title)」")
                    }
                    pendingDeleteABS = nil
                }
                Button("取消", role: .cancel) { pendingDeleteABS = nil }
            } message: {
                Text("只删配置和密码，服务器上的有声书不受影响。")
            }
            .task {
                await statusStore.probe(accounts: all, store: store, force: false)
                await absStatusStore.probe(accounts: absAccounts.accounts, force: false)
            }
        }
    }

    /// 打开 App 时默认看的那套：当前类型 + 该类型的当前账号。
    private func isCurrent(_ account: AppStore.AccountRef) -> Bool {
        account.kind == store.serverKind
            && account.id == store.activeAccountID(account.kind)
    }

    /// 表单收起后：新增的直接进那台服务器的浏览页（刚连通测试过，
    /// 顺手点绿，不用再探一次）；编辑过的重测一次。
    private func sheetDismissed() {
        if let id = pendingOpenID,
           let account = store.allAccounts.first(where: { $0.id == id }) {
            statusStore.markOnline(id)
            path.append(.account(account))
        }
        pendingOpenID = nil
        if pendingGoToListen {
            pendingGoToListen = false
            goToListen(fallbackPrefix: "听书服务器已添加。")
        }
        Task { await statusStore.probe(accounts: all, store: store, force: false) }
    }

    /// 跳听书 Tab；标签被关掉时弹提示说明去哪打开（带上已切换的结果，
    /// 不然点了没跳走会以为没切成功）。
    private func goToListen(fallbackPrefix: String) {
        if let onGoToListen {
            onGoToListen()
        } else {
            showToast("\(fallbackPrefix)听书标签在设置里关着，去「设置 → 阅读与显示 → 底栏标签」打开「听书」")
        }
    }

    // MARK: - 听书服务器（Audiobookshelf）

    @ViewBuilder
    private var absSection: some View {
        if !absAccounts.accounts.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("听书服务器")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(absAccounts.accounts) { account in
                        Button {
                            absAccounts.setActive(account.id)
                            goToListen(fallbackPrefix: "已切到「\(account.title)」。")
                        } label: {
                            ABSResourceCard(
                                account: account,
                                status: absStatusStore.status(for: account.id),
                                probing: absStatusStore.probing.contains(account.id),
                                isCurrent: account.id == absAccounts.activeAccountId)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                sheet = .editABS(account)
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            Button {
                                absAccounts.setActive(account.id)
                                showToast("已切到「\(account.title)」")
                            } label: {
                                Label("设为当前", systemImage: "checkmark.circle")
                            }
                            Button(role: .destructive) {
                                pendingDeleteABS = account
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 图源（Aidoku 社区源）

    /// 图源与服务器同列资源库（3.46 合并，原独立图源 Tab 取消）：
    /// 一源一张卡，点进浏览页；末尾固定一张添加卡。
    private var aidokuSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("图源")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(aidokuStore.installed) { source in
                    NavigationLink {
                        AidokuSourceBrowseView(source: source).hidesRootBar()
                    } label: {
                        aidokuCard(source)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            aidokuStore.remove(sourceID: source.id)
                        } label: {
                            Label("删除图源", systemImage: "trash")
                        }
                    }
                }
                NavigationLink {
                    AidokuCatalogView().hidesRootBar()
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12,
                                             style: .continuous)
                                .fill(Color(.tertiarySystemFill))
                                .frame(width: 40, height: 40)
                            Image(systemName: "plus")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("添加图源")
                                .font(.subheadline.weight(.semibold))
                            Text("社区漫画源")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 18,
                                             style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18,
                                         style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.05),
                                          lineWidth: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 18,
                                                   style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func aidokuCard(_ source: InstalledAidokuSource) -> some View {
        HStack(spacing: 12) {
            AidokuSourceIconView(source: source, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text("v\(source.version)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 18,
                                         style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.05), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 18,
                                       style: .continuous))
    }

    // MARK: - 本地文件

    /// 本地导入的漫画（系统「文件」App 里拷进来的）也算一类资源，固定一张卡。
    private var localCard: some View {
        NavigationLink {
            LocalLibraryView().hidesRootBar()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(.tertiarySystemFill))
                        .frame(width: 40, height: 40)
                    Image(systemName: "internaldrive")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("本地文件")
                        .font(.subheadline.weight(.semibold))
                    Text("从「文件」App 导入的漫画")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.05), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 空态

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text("还没有添加服务器")
                .font(.headline)
            Text("点右上角 ＋ 选 WebDAV 或 Komga，填好地址就会出现在这里。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                sheet = .add(.webdav)
            } label: {
                Label("添加服务器", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: - Toast

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            Text(toast)
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassPanel(cornerRadius: 16)
                .padding(.top, 6)
                .transition(.opacity)
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.15)) { toast = text }
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if toast == text {
                withAnimation(.easeIn(duration: 0.2)) { toast = nil }
            }
        }
    }

}

// MARK: - 卡片

private struct ABSResourceCard: View {
    let account: ABSAccountStore.Account
    let status: ABSStatusStore.Status
    let probing: Bool
    let isCurrent: Bool

    private var accent: Color { .purple }

    private var dotColor: Color {
        switch status {
        case .online: return .green
        case .offline: return .red.opacity(0.7)
        case .authFailed: return .orange
        case .unknown: return Color.secondary.opacity(0.35)
        }
    }

    private var statusText: String {
        switch status {
        case .online: return "在线"
        case .offline: return "连不上"
        case .authFailed: return "凭据有问题"
        case .unknown: return probing ? "检测中" : "未检测"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(account.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.14))
                        .frame(width: 32, height: 32)
                    Image(systemName: "headphones")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(accent)
                }
            }

            Text(account.baseURL?.host ?? account.baseURLString)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5, height: 5)
                Text("Audiobookshelf")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if isCurrent {
                    Text("当前")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(accent.opacity(0.14), in: Capsule())
                }
                Spacer(minLength: 0)
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(status == .authFailed ? Color.orange : Color(.tertiaryLabel))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(LinearGradient(colors: [accent.opacity(0.12),
                                              Color(.secondarySystemGroupedBackground)],
                                     startPoint: .topLeading,
                                     endPoint: .bottomTrailing))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct ResourceCard: View {
    let account: AppStore.AccountRef
    let status: ServerStatusStore.Status
    let probing: Bool
    let isCurrent: Bool

    private var accent: Color {
        account.kind == .webdav ? .blue : .green
    }

    private var dotColor: Color {
        switch status {
        case .online: return .green
        case .offline: return .red.opacity(0.7)
        case .authFailed: return .orange
        case .unknown: return Color.secondary.opacity(0.35)
        }
    }

    private var statusText: String {
        switch status {
        case .online: return "在线"
        case .offline: return "连不上"
        case .authFailed: return "凭据有问题"
        case .unknown: return probing ? "检测中" : "未检测"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(account.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.14))
                        .frame(width: 32, height: 32)
                    Image(systemName: account.kind.icon)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(accent)
                }
            }

            Text(account.subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5, height: 5)
                Text(account.kind.title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if isCurrent {
                    Text("当前")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(accent.opacity(0.14), in: Capsule())
                }
                Spacer(minLength: 0)
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(status == .authFailed ? Color.orange : Color(.tertiaryLabel))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(LinearGradient(colors: [accent.opacity(0.12),
                                              Color(.secondarySystemGroupedBackground)],
                                     startPoint: .topLeading,
                                     endPoint: .bottomTrailing))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}
