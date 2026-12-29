import SwiftUI

/// 添加图源：填源列表地址（默认社区列表）→ 拉索引 → 搜索/安装。
///
/// 进页面自动加载默认列表，用户不用先点一次「加载」；
/// 改了地址再点加载（或键盘回车）才换列表。
/// 社区列表有两百多个源，靠 List 的懒加载行渲染，不用分页。
struct AidokuCatalogView: View {
    @ObservedObject private var store = AidokuSourceStore.shared

    @State private var listURLString = AidokuSourceStore.defaultListURLString
    /// 当前 entries 对应的列表地址：图标相对路径和安装都要用它，
    /// 不能拿输入框里还没加载的新地址去拼旧列表的图标。
    @State private var loadedListURL: URL?
    @State private var entries: [AidokuIndexEntry] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var didAutoLoad = false
    @State private var query = ""
    /// 正在安装的源 id。只允许同时装一个（见 install 注释），
    /// 用集合是为了一行显示转圈、其余行禁用时判断方便。
    @State private var installingIDs: Set<String> = []
    /// 语言筛选：默认只看中文源（Yuan 定），选择持久化。
    /// "all" = 全部，其余按语言代码前缀匹配（zh 含 zh-Hans/zh-Hant）。
    @AppStorage("mangadock.aidoku.catalogLanguage")
    private var languageFilter = "zh"
    @State private var alertText: String?
    @State private var showAlert = false

    private var filteredEntries: [AidokuIndexEntry] {
        var result = entries
        if languageFilter != "all" {
            result = result.filter { entry in
                (entry.languages ?? []).contains {
                    $0.lowercased().hasPrefix(languageFilter)
                }
            }
        }
        let keyword = query.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return result }
        return result.filter {
            $0.name.localizedCaseInsensitiveContains(keyword)
                || $0.id.localizedCaseInsensitiveContains(keyword)
        }
    }

    /// 筛选芯片：全部 + 列表里实际有的主要语言（带计数）。
    private var languageChips: [(code: String, label: String)] {
        let known: [(String, String)] = [
            ("zh", "中文"), ("en", "英文"), ("ja", "日文"),
            ("ko", "韩文"), ("multi", "多语言"),
        ]
        var chips: [(String, String)] = [("all", "全部 \(entries.count)")]
        for (code, label) in known {
            let count = entries.filter { entry in
                (entry.languages ?? []).contains {
                    $0.lowercased().hasPrefix(code)
                }
            }.count
            if count > 0 {
                chips.append((code, "\(label) \(count)"))
            }
        }
        return chips
    }

    private var languageFilterSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(languageChips, id: \.code) { chip in
                        Button {
                            languageFilter = chip.code
                        } label: {
                            Text(chip.label)
                                .font(.subheadline.weight(
                                    languageFilter == chip.code
                                        ? .semibold : .regular))
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .background(
                                    languageFilter == chip.code
                                        ? Color.accentColor.opacity(0.18)
                                        : Color(.tertiarySystemFill),
                                    in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 16,
                                      bottom: 4, trailing: 16))
        } header: {
            Text("语言")
        }
    }

    var body: some View {
        List {
            listURLSection
            if !entries.isEmpty {
                languageFilterSection
            }
            entriesSection
        }
        .navigationTitle("添加图源")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜图源名或 ID")
        .task {
            // 只自动加载一次：从别的页面返回时不要把列表刷掉重拉
            guard !didAutoLoad else { return }
            didAutoLoad = true
            await load()
        }
        .alert("出错了", isPresented: $showAlert, presenting: alertText) { _ in
            Button("好", role: .cancel) {}
        } message: { text in
            Text(text)
        }
    }

    // MARK: - 源列表地址

    private var listURLSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ForEach(AidokuSourceStore.builtinLists,
                            id: \.url) { item in
                        Button {
                            listURLString = item.url
                            Task { await load() }
                        } label: {
                            Text(item.name)
                                .font(.subheadline.weight(
                                    listURLString == item.url
                                        ? .semibold : .regular))
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .background(
                                    listURLString == item.url
                                        ? Color.accentColor.opacity(0.18)
                                        : Color(.tertiarySystemFill),
                                    in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                TextField("源列表地址", text: $listURLString)
                    .font(.footnote)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { Task { await load() } }
                    .frame(minHeight: 44)
                Button {
                    Task { await load() }
                } label: {
                    HStack(spacing: 8) {
                        if isLoading {
                            ProgressView()
                        }
                        Text(isLoading ? "加载中…" : "加载源列表")
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(isLoading)
            }
            .padding(.vertical, 4)
        } header: {
            Text("源列表")
        } footer: {
            Text("内置社区列表与 MIWU 列表，也可以换成其他列表地址。")
        }
    }

    // MARK: - 源列表

    @ViewBuilder
    private var entriesSection: some View {
        if let loadError, entries.isEmpty {
            Section {
                // 复用全 App 的错误态：信息 + 重试，和其他页面一致
                ErrorStateView(message: loadError) {
                    Task { await load() }
                }
                .listRowSeparator(.hidden)
            }
        } else if isLoading && entries.isEmpty {
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在加载源列表…")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                .frame(minHeight: 44)
            }
        } else {
            Section("图源（\(filteredEntries.count)）") {
                if filteredEntries.isEmpty {
                    Text(query.trimmingCharacters(in: .whitespaces).isEmpty
                         ? "这个列表里没有图源。"
                         : "没有匹配「\(query)」的图源。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(minHeight: 44)
                } else {
                    ForEach(filteredEntries) { entry in
                        entryRow(entry)
                    }
                }
            }
        }
    }

    private func entryRow(_ entry: AidokuIndexEntry) -> some View {
        HStack(spacing: 12) {
            catalogIcon(entry)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .lineLimit(1)
                Text(subtitle(for: entry))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if !entry.isSupported {
                    Text(unsupportedText(for: entry))
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            installButton(for: entry)
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }

    private func subtitle(for entry: AidokuIndexEntry) -> String {
        var parts = ["v\(entry.version)"]
        if let languages = entry.languages, !languages.isEmpty {
            parts.append(languages.joined(separator: " · "))
        }
        return parts.joined(separator: " · ")
    }

    private func unsupportedText(for entry: AidokuIndexEntry) -> String {
        if let minVersion = entry.minAppVersion, !minVersion.isEmpty {
            return "需要更高版本的图源 API（minAppVersion \(minVersion)），暂不支持"
        }
        return "需要更高版本的图源 API，暂不支持"
    }

    /// 目录图标走 AsyncImage 直接拉远程图 —— 还没安装的源没有 runner，
    /// 不需要也不应该经源改写请求。
    @ViewBuilder
    private func catalogIcon(_ entry: AidokuIndexEntry) -> some View {
        let iconURL = loadedListURL.flatMap { entry.resolvedIconURL(listURL: $0) }
        AsyncImage(url: iconURL) { phase in
            if let image = phase.image {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.15)
                    Image(systemName: "puzzlepiece.extension")
                        .font(.system(size: 20, weight: .light))
                        .foregroundColor(.secondary)
                }
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 安装按钮

    /// 四种状态：暂不支持 / 已安装（同版或更新）/ 可更新 / 未安装。
    /// 安装中显示转圈；同时只装一个，其余安装按钮先禁用 ——
    /// store 的安装要写已安装列表，并发写没必要冒这个险。
    @ViewBuilder
    private func installButton(for entry: AidokuIndexEntry) -> some View {
        if installingIDs.contains(entry.id) {
            ProgressView()
                .frame(minWidth: 76, minHeight: 44)
        } else if !entry.isSupported {
            statusButton(title: "暂不支持", enabled: false) {}
        } else if let installedVersion = store.installedVersion(of: entry.id) {
            if installedVersion >= entry.version {
                statusButton(title: "已安装", enabled: false) {}
            } else {
                statusButton(title: "更新到 v\(entry.version)",
                             enabled: installingIDs.isEmpty) {
                    install(entry)
                }
            }
        } else {
            statusButton(title: "安装", enabled: installingIDs.isEmpty) {
                install(entry)
            }
        }
    }

    private func statusButton(title: String, enabled: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.medium))
                // 小按钮命中区撑到 44pt 高，宽度给足免得文字挤压
                .frame(minWidth: 76, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .disabled(!enabled)
    }

    // MARK: - 加载 / 安装

    @MainActor
    private func load() async {
        let trimmed = listURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme == "http" || url.scheme == "https" else {
            loadError = "源列表地址无效，请检查后重试。"
            entries = []
            return
        }
        isLoading = true
        loadError = nil
        do {
            let fetched = try await store.fetchIndex(listURL: url)
            entries = fetched
            loadedListURL = url
        } catch {
            // 加载失败保留旧列表（如果有），只在空列表时整页报错；
            // 有旧数据时把错误弹出来，别让用户以为换列表成功了。
            if entries.isEmpty {
                loadError = error.localizedDescription
            } else {
                alertText = error.localizedDescription
                showAlert = true
            }
        }
        isLoading = false
    }

    private func install(_ entry: AidokuIndexEntry) {
        guard installingIDs.isEmpty, let listURL = loadedListURL else { return }
        installingIDs.insert(entry.id)
        Task { @MainActor in
            do {
                try await store.install(entry: entry, listURL: listURL)
            } catch {
                alertText = "安装「\(entry.name)」失败：\(error.localizedDescription)"
                showAlert = true
            }
            installingIDs.remove(entry.id)
        }
    }
}
