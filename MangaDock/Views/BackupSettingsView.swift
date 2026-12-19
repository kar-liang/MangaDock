import SwiftUI
import UniformTypeIdentifiers

/// 数据备份设置页（3.36）：导出/导入本地备份文件。
/// 备份含服务器密码，导出可设密码加密；恢复为覆盖式，
/// 覆盖前自动另存一份「恢复前备份」可回滚。
struct BackupSettingsView: View {
    @EnvironmentObject private var store: AppStore

    @State private var currentSummary: BackupSummary?
    @State private var exportPassword = ""
    @State private var exportDocument: BackupFileDocument?
    @State private var showExporter = false
    @State private var showImporter = false

    @State private var pendingData: Data?
    @State private var pendingEncrypted = false
    @State private var importPassword = ""
    @State private var showPasswordPrompt = false
    /// 密码页点「继续」后暂存的密码：等 sheet 完全收起再解码，
    /// 否则紧接着弹的确认/错误 alert 会被 sheet 的收起动画吞掉
    @State private var passwordToDecode: String?
    @State private var pendingPayload: BackupPayload?
    @State private var pendingSummary: BackupSummary?
    @State private var showRestoreConfirm = false

    @State private var preRestoreURL: URL?
    @State private var preRestoreSummary: BackupSummary?
    @State private var localBackups: [LocalBackup] = []

    private struct LocalBackup: Identifiable {
        var url: URL
        var summary: BackupSummary?
        var sizeText: String
        var id: String { url.path }
    }

    @State private var resultMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        List {
            Section {
                if let currentSummary {
                    LabeledContent("服务器账号", value: "\(currentSummary.serverCount) 个")
                    LabeledContent("书架", value: "\(currentSummary.shelfCount) 本")
                    LabeledContent("私密书架", value: "\(currentSummary.privateShelfCount) 本")
                    LabeledContent("最近阅读", value: "\(currentSummary.recentCount) 条")
                    LabeledContent("有声书账号", value: "\(currentSummary.absAccountCount) 个")
                } else {
                    Text("正在统计…").foregroundStyle(.secondary)
                }
            } header: {
                Text("当前数据")
            }

            Section {
                SecureField("备份密码（可选，留空为明文）", text: $exportPassword)
                    .textContentType(.newPassword)
                Button {
                    exportBackup()
                } label: {
                    Label("导出备份文件", systemImage: "square.and.arrow.up")
                }
            } header: {
                Text("导出")
            } footer: {
                Text("备份包含服务器配置、书架、阅读记录、听书账号与全部设置，以及钥匙串里的密码。设了密码的文件恢复时需输入同一密码；明文文件请妥善保管，不要外传。下载的章节与本地导入的漫画文件不在备份内。")
            }

            Section {
                ForEach(localBackups) { backup in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(backup.url.lastPathComponent)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        if let summary = backup.summary, summary.encrypted {
                            // 加密备份不解码就看不到内容，别显示假的 0 个/0 本
                            Text("\(summary.createdAt.formatted(date: .abbreviated, time: .shortened)) · 已加密 · \(backup.sizeText)（输入密码后显示内容）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if let summary = backup.summary {
                            Text("\(summary.createdAt.formatted(date: .abbreviated, time: .shortened)) · 服务器 \(summary.serverCount) 个 · 书架 \(summary.shelfCount) 本 · \(backup.sizeText)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(backup.sizeText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Button("用这份恢复") {
                            beginRestore(from: backup.url)
                        }
                        .font(.subheadline)
                    }
                }
                Button {
                    showImporter = true
                } label: {
                    Label("从其他位置导入备份文件", systemImage: "square.and.arrow.down")
                }
                if let preRestoreURL, let preRestoreSummary {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("恢复前备份")
                            .font(.subheadline.weight(.medium))
                        Text("\(preRestoreSummary.createdAt.formatted(date: .abbreviated, time: .shortened)) · 服务器 \(preRestoreSummary.serverCount) 个 · 书架 \(preRestoreSummary.shelfCount) 本")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("用这份回滚") {
                            beginRestore(from: preRestoreURL)
                        }
                        .font(.subheadline)
                    }
                }
            } header: {
                Text("恢复")
            } footer: {
                Text("上面列出的是 App 文档目录里的备份文件（导出时存到「漫画坞」文件夹的会出现在这里），点「用这份恢复」即可；备份在其他位置时用导入按钮选文件。恢复会覆盖当前全部数据（下载的章节文件不受影响），覆盖前会自动把当前数据存为「恢复前备份」，误恢复可回滚。")
            }
        }
        .navigationTitle("数据备份")
        .navigationBarTitleDisplayMode(.inline)
        .task { refreshSummaries() }
        .fileExporter(isPresented: $showExporter,
                      document: exportDocument,
                      contentType: .json,
                      defaultFilename: exportFilename) { result in
            switch result {
            case .success:
                refreshSummaries()
                resultMessage = "备份文件已导出。"
            case .failure(let error):
                errorMessage = "导出失败：\(error.localizedDescription)"
            }
            exportDocument = nil
        }
        // .data 兜底：个别设备上 .json 的类型解析会让文件点不动，
        // 放宽到全部文件后靠备份魔数校验把关
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.json, .data]) { result in
            switch result {
            case .success(let url):
                beginRestore(from: url)
            case .failure(let error):
                errorMessage = "读取文件失败：\(error.localizedDescription)"
            }
        }
        .sheet(isPresented: $showPasswordPrompt, onDismiss: {
            if let password = passwordToDecode {
                passwordToDecode = nil
                decodePending(password: password)
            }
        }) {
            passwordPrompt
        }
        .alert("覆盖恢复？", isPresented: $showRestoreConfirm) {
            Button("覆盖恢复", role: .destructive) { performRestore() }
            Button("取消", role: .cancel) { clearPending() }
        } message: {
            if let pendingSummary {
                Text(restoreConfirmText(pendingSummary))
            }
        }
        .alert("完成", isPresented: Binding(
            get: { resultMessage != nil },
            set: { if !$0 { resultMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(resultMessage ?? "")
        }
        .alert("出错了", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var passwordPrompt: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("备份密码", text: $importPassword)
                        .textContentType(.password)
                } footer: {
                    Text("这份备份导出时设了密码，输入正确密码后继续恢复。")
                }
            }
            .navigationTitle("输入备份密码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        showPasswordPrompt = false
                        clearPending()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("继续") {
                        passwordToDecode = importPassword
                        showPasswordPrompt = false
                    }
                    .disabled(importPassword.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var exportFilename: String {
        "MangaDock备份-\(DateFormatter.backupStamp.string(from: Date()))"
    }

    private func refreshSummaries() {
        currentSummary = BackupService.summary(
            of: BackupService.collect(), encrypted: false)
        localBackups = BackupService.backupFiles(
            in: BackupService.documentsDirectory()).map { url in
            var summary: BackupSummary?
            if let data = try? Data(contentsOf: url),
               let info = try? BackupService.inspect(data),
               !info.encrypted,
               let payload = try? BackupService.decode(data, password: nil) {
                summary = BackupService.summary(of: payload, encrypted: false)
            } else if let data = try? Data(contentsOf: url),
                      let info = try? BackupService.inspect(data),
                      info.encrypted {
                summary = BackupSummary(
                    createdAt: (try? url.resourceValues(
                        forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate ?? Date(),
                    appVersion: "", serverCount: 0, shelfCount: 0,
                    privateShelfCount: 0, recentCount: 0,
                    absAccountCount: 0, encrypted: true)
            }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return LocalBackup(
                url: url, summary: summary,
                sizeText: ByteCountFormatter.string(
                    fromByteCount: Int64(size), countStyle: .file))
        }
        preRestoreURL = BackupService.latestPreRestoreSnapshot()
        if let preRestoreURL,
           let data = try? Data(contentsOf: preRestoreURL),
           let payload = try? BackupService.decode(data, password: nil) {
            preRestoreSummary = BackupService.summary(of: payload, encrypted: false)
        } else {
            preRestoreSummary = nil
        }
    }

    private func exportBackup() {
        do {
            let payload = BackupService.collect()
            let data = try BackupService.encode(
                payload, password: exportPassword.isEmpty ? nil : exportPassword)
            exportDocument = BackupFileDocument(data: data)
            showExporter = true
        } catch {
            errorMessage = "生成备份失败：\(error.localizedDescription)"
        }
    }

    private func beginRestore(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            AppLog.warn(.app, "备份恢复：读不到文件 \(url.lastPathComponent)")
            errorMessage = "读不到这个文件。"
            return
        }
        pendingData = data
        do {
            let info = try BackupService.inspect(data)
            AppLog.info(.app, "备份恢复：已选 \(url.lastPathComponent)（\(data.count) 字节，加密=\(info.encrypted)，格式 v\(info.formatVersion)）")
            pendingEncrypted = info.encrypted
            if info.encrypted {
                importPassword = ""
                showPasswordPrompt = true
            } else {
                decodePending(password: nil)
            }
        } catch {
            errorMessage = error.localizedDescription
            clearPending()
        }
    }

    private func decodePending(password: String?) {
        guard let pendingData else { return }
        do {
            let payload = try BackupService.decode(pendingData, password: password)
            pendingPayload = payload
            pendingSummary = BackupService.summary(
                of: payload, encrypted: pendingEncrypted)
            showRestoreConfirm = true
        } catch let error as BackupError where error == .wrongPassword {
            errorMessage = "备份密码不对，请重新导入再试。"
            clearPending()
        } catch {
            errorMessage = error.localizedDescription
            clearPending()
        }
    }

    private func restoreConfirmText(_ summary: BackupSummary) -> String {
        """
        备份时间：\(summary.createdAt.formatted(date: .abbreviated, time: .shortened))（App \(summary.appVersion)）
        服务器账号 \(summary.serverCount) 个 · 书架 \(summary.shelfCount) 本 · 私密书架 \(summary.privateShelfCount) 本
        最近阅读 \(summary.recentCount) 条 · 有声书账号 \(summary.absAccountCount) 个

        恢复后当前数据会被这份备份覆盖。覆盖前会自动保存一份「恢复前备份」。
        """
    }

    private func performRestore() {
        guard let pendingPayload else { return }
        BackupService.savePreRestoreSnapshot()
        BackupService.apply(pendingPayload)
        BackupService.reloadAllStores(appStore: store)
        clearPending()
        refreshSummaries()
        // 等确认 alert 收起后再弹完成提示，避免两个 alert 抢呈现
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            resultMessage = "恢复完成，数据已刷新。覆盖前的数据已存为「恢复前备份」，在本页下方可回滚。"
        }
    }

    private func clearPending() {
        pendingData = nil
        pendingPayload = nil
        pendingSummary = nil
        pendingEncrypted = false
        importPassword = ""
    }
}

/// fileExporter 用的文档包装
struct BackupFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
