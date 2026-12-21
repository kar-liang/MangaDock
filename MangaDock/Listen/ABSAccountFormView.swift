import SwiftUI

/// 添加/编辑 Audiobookshelf 服务器：与漫画 AddServerView 同一套路——
/// 粘贴整条地址自动拆分、保存前真登录验证、失败逐条给对症提示。
/// 地址与账号只存本机（钥匙串），不经过任何第三方。
struct ABSAccountFormView: View {
    var editing: ABSAccountStore.Account?
    var onSaved: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var accountStore = ABSAccountStore.shared

    @State private var name = ""
    @State private var secure = true
    @State private var host = ""
    @State private var port = ""
    @State private var path = ""
    @State private var username = ""
    @State private var password = ""
    @State private var isSaving = false
    @State private var failures: [String] = []

    private var isEditing: Bool { editing != nil }

    private var composedURL: String {
        var text = (secure ? "https://" : "http://") + host.trimmingCharacters(in: .whitespaces)
        let portText = port.trimmingCharacters(in: .whitespaces)
        if !portText.isEmpty { text += ":\(portText)" }
        var pathText = path.trimmingCharacters(in: .whitespaces)
        if !pathText.isEmpty {
            if !pathText.hasPrefix("/") { pathText = "/" + pathText }
            text += pathText
        }
        return text
    }

    private var canSave: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && (isEditing || !password.isEmpty)
            && !isSaving
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("显示名（可选）", text: $name)
                        .autocorrectionDisabled()
                }
                Section {
                    Picker("协议", selection: $secure) {
                        Text("HTTPS").tag(true)
                        Text("HTTP").tag(false)
                    }
                    .pickerStyle(.segmented)
                    TextField("主机（如 abs.example.com，可粘贴整条地址）", text: $host)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onChange(of: host) { _, newValue in
                            autoSplitPastedAddress(newValue)
                        }
                    HStack(spacing: 8) {
                        TextField("端口（留空用默认）", text: $port)
                            .keyboardType(.numberPad)
                        portChip("3333", value: "3333")
                        portChip("默认", value: "")
                    }
                    TextField("路径（反代子路径时填）", text: $path)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("服务器")
                } footer: {
                    Text(composedURL.isEmpty ? "" : "将连接：\(composedURL)")
                }
                Section("账号") {
                    TextField("用户名", text: $username)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField(isEditing ? "密码（留空不改）" : "密码", text: $password)
                }
                if !failures.isEmpty {
                    Section {
                        ForEach(failures, id: \.self) { failure in
                            Label(failure, systemImage: "xmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    } header: {
                        Text("连接失败")
                    }
                }
            }
            .navigationTitle(isEditing ? "编辑听书服务器" : "添加听书服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button(isEditing ? "保存" : "连接并保存") {
                            Task { await save() }
                        }
                        .disabled(!canSave)
                    }
                }
            }
            .onAppear { prefill() }
        }
    }

    private func portChip(_ title: String, value: String) -> some View {
        Button {
            port = value
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(port == value ? Color.accentColor.opacity(0.18) : Color(.tertiarySystemFill),
                            in: Capsule())
                .foregroundStyle(port == value ? Color.accentColor : .secondary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func prefill() {
        guard let editing, let url = editing.baseURL else { return }
        name = editing.name
        username = editing.username
        secure = url.scheme == "https"
        host = url.host ?? ""
        port = url.port.map(String.init) ?? ""
        path = url.path == "/" ? "" : url.path
    }

    /// 粘贴整条地址时自动拆到协议/主机/端口/路径（复用漫画侧的拆分逻辑）。
    private func autoSplitPastedAddress(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains("://") || text.contains("/") else { return }
        let parts = AddServerView.split(text)
        guard !parts.host.isEmpty else { return }
        secure = parts.secure
        host = parts.host
        port = parts.port
        path = parts.path
    }

    private func save() async {
        failures = []
        isSaving = true
        defer { isSaving = false }

        guard let base = URL(string: composedURL) else {
            failures = ["地址格式不对"]
            return
        }
        // 先确认是 ABS 服务器，再登录——失败原因分得清
        do {
            let status = try await ABSClient.checkServer(base: base)
            guard status.app == "audiobookshelf" else {
                failures = ["这台服务器不是 Audiobookshelf（/status 返回异常）"]
                return
            }
        } catch {
            failures = [hint(for: error, stage: "连通性检查")]
            return
        }

        do {
            if let editing {
                var updated = editing
                updated.name = name
                updated.baseURLString = composedURL
                updated.username = username.trimmingCharacters(in: .whitespaces)
                try await accountStore.updateAccount(
                    updated, password: password.isEmpty ? nil : password)
                ABSStatusStore.shared.resetAfterEdit(updated.id)
                onSaved(updated.id)
            } else {
                let account = try await accountStore.addAccount(
                    name: name, baseURLString: composedURL,
                    username: username.trimmingCharacters(in: .whitespaces),
                    password: password)
                ABSStatusStore.shared.markOnline(account.id)
                onSaved(account.id)
            }
            dismiss()
        } catch {
            failures = [hint(for: error, stage: "登录")]
        }
    }

    private func hint(for error: Error, stage: String) -> String {
        if let absError = error as? ABSClient.ABSError {
            switch absError {
            case .authFailed:
                return "\(stage)失败：用户名或密码不对"
            case .http(let code):
                return "\(stage)失败：服务器返回 \(code)\(code == 404 ? "，路径可能不对" : "")"
            case .badResponse(let detail):
                return "\(stage)失败：服务器返回了看不懂的内容\(detail.isEmpty ? "，地址可能指错了服务" : "（\(detail)）")"
            case .sessionExpired:
                return "\(stage)失败：会话失效"
            }
        }
        return "\(stage)失败：\(NetErrorText.friendly(error))"
    }
}
