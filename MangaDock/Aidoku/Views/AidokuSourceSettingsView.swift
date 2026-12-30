import SwiftUI

/// 图源静态设置页（二期 P1）：渲染 settings.json 声明的设置项，
/// 改动直接写回该源的 defaults，源下次 get 就能读到。
/// login 的 basic 流 P3 已接（AidokuBasicLoginRow），
/// web 登录 P5 已接（AidokuWebLoginRow）；button 仍只占位。
struct AidokuSourceSettingsView: View {
    let source: InstalledAidokuSource
    /// 子页面（page 型）传入自己的 items；nil = 顶层 settings.json。
    var items: [AidokuSettingItem]?

    private var defaults: AidokuHostDefaults {
        AidokuHostDefaults(sourceID: source.id)
    }

    /// 改动后自增，强制整页按 defaults 最新值重渲染
    /// （requires 条件显隐也靠这个刷新）。
    @State private var revision = 0
    /// P6 动态设置（get_settings），顶层加载后与静态合并。
    @State private var dynamicItems: [AidokuSettingItem] = []
    @State private var dynamicLoaded = false

    private var resolvedItems: [AidokuSettingItem] {
        if let items { return items }
        return AidokuSettingItem.merged(static: source.settings,
                                        dynamic: dynamicItems)
    }

    /// 设置变更通知（P6）：item 声明了 notification 就发给源，
    /// fire-and-forget，不阻塞写回与重渲染。
    private func notifyIfNeeded(_ item: AidokuSettingItem) {
        guard let notification = item.notification,
              !notification.isEmpty else { return }
        Task { @MainActor in
            if let runner = try? AidokuSourceStore.shared
                .runner(for: source.id) {
                await runner.notify(notification)
            }
        }
    }

    var body: some View {
        List {
            ForEach(Array(resolvedItems.enumerated()), id: \.offset) { _, item in
                if item.isVisible(defaults: defaults) {
                    section(for: item)
                }
            }
        }
        .id(revision)
        .navigationTitle(items == nil ? "\(source.name) 设置" : "设置")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // 只在顶层拉动态设置；子页面 items 已是合并后的子集。
            // 源没实现 get_settings 返回 nil，静默只用静态。
            guard items == nil, !dynamicLoaded else { return }
            dynamicLoaded = true
            if let runner = try? AidokuSourceStore.shared
                .runner(for: source.id),
               let dynamic = try? await runner.dynamicSettings() {
                dynamicItems = dynamic ?? []
                // 动态项声明的默认值补注入（只填缺失，不覆盖
                // 用户已改的值，与静态注入同一规则）
                let defaults = AidokuHostDefaults(sourceID: source.id)
                for item in AidokuSettingItem.flattened(dynamicItems) {
                    if let key = item.key,
                       let value = item.defaultDefaultsValue {
                        defaults.setValueIfAbsent(value, forKey: key)
                    }
                }
                revision += 1
            }
        }
    }

    // row 会递归调用自身（group 嵌套/page 子页），some View 推导
    // 会自引用报错，统一用 AnyView 断开
    private func section(for item: AidokuSettingItem) -> AnyView {
        if item.type == "group" {
            return AnyView(
            Section {
                ForEach(Array((item.items ?? []).enumerated()),
                        id: \.offset) { _, child in
                    if child.isVisible(defaults: defaults) {
                        row(for: child)
                    }
                }
            } header: {
                if let title = item.title { Text(title) }
            } footer: {
                if let footer = item.footer { Text(footer) }
            })
        } else {
            return AnyView(Section {
                row(for: item)
            } footer: {
                if let footer = item.footer { Text(footer) }
            })
        }
    }

    private func row(for item: AidokuSettingItem) -> AnyView {
        AnyView(rowContent(for: item))
    }

    @ViewBuilder
    private func rowContent(for item: AidokuSettingItem) -> some View {
        switch item.type {
        case "group":
            // group 嵌在 group 里时摊开渲染子项
            ForEach(Array((item.items ?? []).enumerated()),
                    id: \.offset) { _, child in
                if child.isVisible(defaults: defaults) {
                    row(for: child)
                }
            }
        case "page":
            NavigationLink {
                AidokuSourceSettingsView(source: source,
                                         items: item.items ?? [])
            } label: {
                titleLabel(item)
            }
        case "switch":
            Toggle(isOn: boolBinding(item)) {
                titleLabel(item)
            }
            .frame(minHeight: 44)
        case "text":
            AidokuTextSettingRow(item: item, defaults: defaults) {
                revision += 1
                notifyIfNeeded(item)
            }
        case "select":
            Picker(selection: stringBinding(item)) {
                ForEach(Array((item.values ?? []).enumerated()),
                        id: \.offset) { index, value in
                    Text(optionTitle(item, index: index, value: value))
                        .tag(value)
                }
            } label: {
                titleLabel(item)
            }
            .frame(minHeight: 44)
        case "segment":
            VStack(alignment: .leading, spacing: 8) {
                titleLabel(item)
                Picker(item.title ?? "", selection: intBinding(item)) {
                    ForEach(Array((item.values ?? []).enumerated()),
                            id: \.offset) { index, value in
                        Text(optionTitle(item, index: index, value: value))
                            .tag(index)
                    }
                }
                .pickerStyle(.segmented)
            }
            .padding(.vertical, 4)
        case "multi-select":
            AidokuMultiSelectSettingRow(item: item, defaults: defaults) {
                revision += 1
                notifyIfNeeded(item)
            }
        case "stepper":
            Stepper(value: doubleBinding(item),
                    in: (item.minimumValue ?? 0)...(item.maximumValue ?? 100),
                    step: item.stepValue ?? 1) {
                HStack {
                    titleLabel(item)
                    Spacer()
                    Text(stepperText(item))
                        .foregroundColor(.secondary)
                }
            }
            .frame(minHeight: 44)
        case "login":
            if item.isBasicLogin, let key = item.key {
                AidokuBasicLoginRow(source: source, item: item,
                                    loginKey: key, defaults: defaults) {
                    revision += 1
                }
            } else if item.isWebLogin, let key = item.key {
                AidokuWebLoginRow(source: source, item: item,
                                  loginKey: key, defaults: defaults) {
                    revision += 1
                }
            } else {
                // oauth 等其他方式还没接，不假装能登
                HStack {
                    titleLabel(item)
                    Spacer()
                    Text("登录功能待接入")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .frame(minHeight: 44)
            }
        case "link":
            if let urlString = item.url, let url = URL(string: urlString) {
                Link(destination: url) {
                    HStack {
                        titleLabel(item)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
            } else {
                titleLabel(item)
            }
        case "editable-list":
            VStack(alignment: .leading, spacing: 4) {
                titleLabel(item)
                let values = stringArrayValue(item)
                Text(values.isEmpty ? "（空）" : values.joined(separator: "、"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        case "button":
            // button 靠 notification 触发源内动作（P6）；
            // 没声明通知的 button 点了也没事发生，禁用明说
            Button {
                notifyIfNeeded(item)
                revision += 1
            } label: {
                titleLabel(item)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(item.notification == nil)
        default:
            // 未知类型：静态展示，不假装能点
            titleLabel(item)
                .frame(minHeight: 44)
        }
    }

    private func titleLabel(_ item: AidokuSettingItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.title ?? item.key ?? item.type)
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func optionTitle(_ item: AidokuSettingItem,
                             index: Int, value: String) -> String {
        if let titles = item.titles, index < titles.count {
            return titles[index]
        }
        return value
    }

    // MARK: - defaults 绑定

    private func boolBinding(_ item: AidokuSettingItem) -> Binding<Bool> {
        Binding(
            get: {
                if let key = item.key,
                   case .bool(let value) = defaults.value(forKey: key) {
                    return value
                }
                if case .bool(let value) = item.defaultDefaultsValue {
                    return value
                }
                return false
            },
            set: { newValue in
                guard let key = item.key else { return }
                defaults.setValue(.bool(newValue), forKey: key)
                revision += 1
                notifyIfNeeded(item)
            })
    }

    private func stringBinding(_ item: AidokuSettingItem) -> Binding<String> {
        Binding(
            get: {
                if let key = item.key,
                   case .string(let value) = defaults.value(forKey: key) {
                    return value
                }
                if case .string(let value) = item.defaultDefaultsValue {
                    return value
                }
                return item.values?.first ?? ""
            },
            set: { newValue in
                guard let key = item.key else { return }
                defaults.setValue(.string(newValue), forKey: key)
                revision += 1
                notifyIfNeeded(item)
            })
    }

    private func intBinding(_ item: AidokuSettingItem) -> Binding<Int> {
        Binding(
            get: {
                if let key = item.key,
                   case .int(let value) = defaults.value(forKey: key) {
                    return Int(value)
                }
                if case .int(let value) = item.defaultDefaultsValue {
                    return Int(value)
                }
                return 0
            },
            set: { newValue in
                guard let key = item.key,
                      let value = Int32(exactly: newValue) else { return }
                defaults.setValue(.int(value), forKey: key)
                revision += 1
                notifyIfNeeded(item)
            })
    }

    private func doubleBinding(_ item: AidokuSettingItem) -> Binding<Double> {
        Binding(
            get: { stepperValue(item) },
            set: { newValue in
                guard let key = item.key else { return }
                // 整数步进存 Int、小数存 Float，与注入类型保持一致
                if case .float = item.defaultDefaultsValue {
                    defaults.setValue(.float(Float(newValue)), forKey: key)
                } else if let value = Int32(exactly: Int(newValue.rounded())) {
                    defaults.setValue(.int(value), forKey: key)
                }
                revision += 1
                notifyIfNeeded(item)
            })
    }

    private func stepperValue(_ item: AidokuSettingItem) -> Double {
        if let key = item.key {
            switch defaults.value(forKey: key) {
            case .int(let value): return Double(value)
            case .float(let value): return Double(value)
            default: break
            }
        }
        switch item.defaultDefaultsValue {
        case .int(let value): return Double(value)
        case .float(let value): return Double(value)
        default: return item.minimumValue ?? 0
        }
    }

    private func stepperText(_ item: AidokuSettingItem) -> String {
        let value = stepperValue(item)
        if value == value.rounded() {
            return String(Int(value))
        }
        return String(format: "%.2f", value)
    }

    private func stringArrayValue(_ item: AidokuSettingItem) -> [String] {
        if let key = item.key,
           case .stringArray(let value) = defaults.value(forKey: key) {
            return value
        }
        if case .stringArray(let value) = item.defaultDefaultsValue {
            return value
        }
        return []
    }
}

/// text 型：本地编辑状态，提交或失焦时写回 defaults。
/// relayToken 这类凭据键由 HostDefaults 自动进 Keychain。
private struct AidokuTextSettingRow: View {
    let item: AidokuSettingItem
    let defaults: AidokuHostDefaults
    var onCommit: () -> Void

    @State private var text = ""
    @State private var loaded = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title ?? item.key ?? "")
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            TextField(item.placeholder ?? "", text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focused)
                .onSubmit { commit() }
                .frame(minHeight: 44)
        }
        .padding(.vertical, 4)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let key = item.key,
               case .string(let value) = defaults.value(forKey: key) {
                text = value
            } else if case .string(let value) = item.defaultDefaultsValue {
                text = value
            }
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { commit() }
        }
    }

    private func commit() {
        guard let key = item.key else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.setValue(.string(trimmed), forKey: key)
        onCommit()
    }
}

/// multi-select 型：每个选项一个开关，选中集合存 StringArray。
private struct AidokuMultiSelectSettingRow: View {
    let item: AidokuSettingItem
    let defaults: AidokuHostDefaults
    var onChange: () -> Void

    @State private var revision = 0

    private var selected: [String] {
        if let key = item.key,
           case .stringArray(let value) = defaults.value(forKey: key) {
            return value
        }
        if case .stringArray(let value) = item.defaultDefaultsValue {
            return value
        }
        return []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title ?? item.key ?? "")
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            ForEach(Array((item.values ?? []).enumerated()),
                    id: \.offset) { index, value in
                Toggle(isOn: binding(for: value)) {
                    Text(optionTitle(index: index, value: value))
                }
                .frame(minHeight: 44)
            }
        }
        .padding(.vertical, 4)
        .id(revision)
    }

    private func optionTitle(index: Int, value: String) -> String {
        if let titles = item.titles, index < titles.count {
            return titles[index]
        }
        return value
    }

    private func binding(for value: String) -> Binding<Bool> {
        Binding(
            get: { selected.contains(value) },
            set: { isOn in
                guard let key = item.key else { return }
                var next = selected
                if isOn {
                    if !next.contains(value) { next.append(value) }
                } else {
                    next.removeAll(where: { $0 == value })
                }
                defaults.setValue(.stringArray(next), forKey: key)
                revision += 1
                onChange()
            })
    }
}

/// basic 登录行（P3）：账号/密码表单、登录中状态、源错误消息
/// 透传、已登录态与登出/重新登录。登录态持久化走
/// AidokuLoginState（密码进 Keychain），重启后直接恢复已登录态。
/// 失效没有源信号可检测，靠这里的「重新登录」手动闭环：
/// 成功才替换旧凭据，失败保留旧状态。
private struct AidokuBasicLoginRow: View {
    let source: InstalledAidokuSource
    let item: AidokuSettingItem
    let loginKey: String
    let defaults: AidokuHostDefaults
    /// 登录态变化后通知父页重渲染（requires 显隐跟着刷新）。
    var onChange: () -> Void

    @State private var username = ""
    @State private var password = ""
    @State private var isLoggingIn = false
    @State private var errorMessage: String?
    /// 已登录时点「重新登录」展开表单；未登录时表单常驻。
    @State private var showsReloginForm = false
    @State private var loaded = false

    private var state: AidokuLoginState {
        AidokuLoginState(defaults: defaults, key: loginKey)
    }

    private var canSubmit: Bool {
        !isLoggingIn
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title ?? "账号登录")
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if state.isLoggedIn && !showsReloginForm {
                loggedInContent
            } else {
                loginForm
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundColor(.red)
            }
        }
        .padding(.vertical, 4)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            // 重启/重进设置页：账号预填已存值，密码不回填
            username = state.username ?? ""
        }
    }

    private var loggedInContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                Text(state.username.map { "已登录（\($0)）" } ?? "已登录")
                    .foregroundColor(.secondary)
            }
            .frame(minHeight: 44)
            HStack(spacing: 16) {
                Button("重新登录") {
                    errorMessage = nil
                    password = ""
                    showsReloginForm = true
                }
                Button("登出", role: .destructive) {
                    state.logout()
                    username = ""
                    password = ""
                    errorMessage = nil
                    onChange()
                }
            }
            .frame(minHeight: 44)
        }
    }

    private var loginForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("账号", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textContentType(.username)
                .disabled(isLoggingIn)
                .frame(minHeight: 44)
            SecureField("密码", text: $password)
                .textContentType(.password)
                .disabled(isLoggingIn)
                .frame(minHeight: 44)
            HStack(spacing: 16) {
                Button {
                    Task { await login() }
                } label: {
                    if isLoggingIn {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("登录中…")
                        }
                    } else {
                        Text(showsReloginForm ? "重新登录" : "登录")
                    }
                }
                .disabled(!canSubmit)
                if showsReloginForm {
                    Button("取消") {
                        errorMessage = nil
                        password = ""
                        showsReloginForm = false
                    }
                    .disabled(isLoggingIn)
                }
            }
            .frame(minHeight: 44)
        }
    }

    @MainActor
    private func login() async {
        guard canSubmit else { return }
        isLoggingIn = true
        errorMessage = nil
        defer { isLoggingIn = false }
        do {
            let runner = try AidokuSourceStore.shared
                .runner(for: source.id)
            let succeeded = try await AidokuBasicLoginFlow.attempt(
                state: state, username: username, password: password
            ) { key, user, pass in
                try await runner.handleBasicLogin(
                    key: key, username: user, password: pass)
            }
            if succeeded {
                password = ""
                showsReloginForm = false
                onChange()
            } else {
                // 源返回 false：没有更具体的消息，不编造原因
                errorMessage = "登录失败：图源返回未通过，"
                    + "请检查账号和密码"
            }
        } catch {
            // 源带消息的失败、未实现、网络错误都在这里透传
            errorMessage = error.localizedDescription
        }
    }
}


/// web 登录行（P5）：弹 WebView 打开登录页（settings 的 url，
/// 缺省源 baseURL），用户登录/过 CF 验证后点「完成」，cookie
/// 回灌 session 并回传源的 handle_web_login；源返回 true
/// 才落登录态标记。取消不改已有状态。
private struct AidokuWebLoginRow: View {
    let source: InstalledAidokuSource
    let item: AidokuSettingItem
    let loginKey: String
    let defaults: AidokuHostDefaults
    var onChange: () -> Void

    @State private var isLoggingIn = false
    @State private var errorMessage: String?

    private var state: AidokuLoginState {
        AidokuLoginState(defaults: defaults, key: loginKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title ?? "网页登录")
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 16) {
                if state.isLoggedIn {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text("已登录")
                            .foregroundColor(.secondary)
                    }
                }
                Button {
                    Task { await login() }
                } label: {
                    if isLoggingIn {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("登录中…")
                        }
                    } else {
                        Text(state.isLoggedIn ? "重新登录" : "打开网页登录")
                    }
                }
                .disabled(isLoggingIn)
                if state.isLoggedIn {
                    Button("登出", role: .destructive) {
                        state.logout()
                        errorMessage = nil
                        onChange()
                    }
                    .disabled(isLoggingIn)
                }
            }
            .frame(minHeight: 44)
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundColor(.red)
            }
        }
        .padding(.vertical, 4)
    }

    @MainActor
    private func login() async {
        guard !isLoggingIn else { return }
        guard let urlString = item.url ?? source.baseURLString,
              let url = URL(string: urlString) else {
            errorMessage = "这个图源没有声明登录页地址"
            return
        }
        isLoggingIn = true
        errorMessage = nil
        defer { isLoggingIn = false }
        // 桥的阻塞 API 不能在主线程调，放后台任务里等用户操作。
        let bridge = AidokuWebViewBridge(
            sourceID: source.id,
            userAgent: AidokuHostContext.userAgent)
        var request = URLRequest(url: url)
        request.setValue(AidokuHostContext.userAgent,
                         forHTTPHeaderField: "User-Agent")
        let presented = await Task.detached {
            bridge.loadBlocking(request: request, forcePresent: true)
        }.value
        guard presented else {
            errorMessage = "已取消网页登录"
            return
        }
        let records = await Task.detached {
            bridge.cookiesBlocking()
        }.value
        do {
            let runner = try AidokuSourceStore.shared
                .runner(for: source.id)
            runner.syncCookies(records)
            let cookies = Dictionary(
                records.map { ($0.name, $0.value) },
                uniquingKeysWith: { _, last in last })
            let succeeded = try await runner.handleWebLogin(
                key: loginKey, cookies: cookies)
            if succeeded {
                state.recordWebSuccess()
                onChange()
            } else {
                errorMessage = "登录失败：图源返回未通过，"
                    + "请确认已在网页里登录成功再点完成"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
