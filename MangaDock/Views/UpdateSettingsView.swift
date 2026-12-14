import SwiftUI
import UIKit

/// 设置 → 关于（检查更新并入这一页，3.7 起不再单设「检查更新」入口）。
///
/// 版本信息来自 GitHub Release。iOS 装包这件事 App 自己做不了，
/// 所以这一页只做到「把 IPA 抓到本机 + 拉起分享面板」，
/// 签名安装交给 LcSign / SideStore / AltStore。
struct UpdateSettingsView: View {
    @ObservedObject private var updater = Updater.shared
    @State private var sharing: URL?

    var body: some View {
        Form {
            Section {
                LabeledContent("当前版本", value: Updater.currentText)
                if let last = updater.lastChecked {
                    LabeledContent("上次检查", value: last.formatted(date: .omitted, time: .shortened))
                }
                Button {
                    Task { await updater.check(manual: true) }
                } label: {
                    HStack {
                        Text("检查更新")
                        Spacer()
                        if case .checking = updater.phase { ProgressView() }
                    }
                }
                .disabled(isBusy)
            } footer: {
                Text("版本信息来自 GitHub Release。启动时会自动静默检查一次（6 小时内不重复），有新版会在设置页标出来。")
            }

            statusSection

            Section {
                LabeledContent("支持格式", value: "CBZ / ZIP / PDF / 图片文件夹")
                Text("不支持 CBR（RAR），CBR 可以先转成 CBZ。PDF 会整本下载后逐页渲染。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } header: {
                Text("关于漫画坞")
            } footer: {
                Text("漫画坞 · 连接你自己的服务器，不经过任何第三方。")
            }
        }
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: Binding(get: { sharing.map { ShareItem(url: $0) } },
                             set: { if $0 == nil { sharing = nil } })) { item in
            ActivityView(items: [item.url])
        }
    }

    private var isBusy: Bool {
        switch updater.phase {
        case .checking, .downloading: return true
        default: return false
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        switch updater.phase {
        case .idle:
            Section {
                Text("点上面的「检查更新」看看有没有新版。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

        case .checking:
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在问 GitHub…").font(.footnote).foregroundStyle(.secondary)
                }
            }

        case .latest(let version):
            Section {
                Label("已是最新 · \(version)", systemImage: "checkmark.seal")
                    .foregroundStyle(.green)
            }

        case .found(let info):
            Section {
                LabeledContent("最新版本", value: info.versionName)
                if let publishedAt = info.publishedAt {
                    LabeledContent("发布于", value: publishedAt.formatted(date: .abbreviated, time: .omitted))
                }
                if let size = info.size {
                    LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
                if !info.notes.isEmpty {
                    Text(info.notes)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button {
                    Task { await updater.download() }
                } label: {
                    Label("下载 IPA", systemImage: "arrow.down.circle")
                }
            } header: {
                Text("有新版本")
            } footer: {
                Text("下载完会存到本机，然后拉起分享面板：可以「存储到文件」，再用 LcSign / SideStore 自签安装。")
            }

        case .downloading(let progress):
            Section {
                if progress >= 0 {
                    ProgressView(value: min(max(progress, 0), 1)) {
                        Text("正在下载 \(Int(progress * 100))%")
                            .font(.footnote)
                    }
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在下载…").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Button("取消下载", role: .destructive) {
                    updater.cancelDownload()
                }
            }

        case .ready(let path):
            Section {
                Label("已下载", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text((path as NSString).lastPathComponent)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    sharing = URL(fileURLWithPath: path)
                } label: {
                    Label("存储到「文件」/ 分享", systemImage: "square.and.arrow.up")
                }
                Button {
                    Task { await updater.check(manual: true) }
                } label: {
                    Text("重新检查").font(.footnote)
                }
            } footer: {
                Text("文件也在「文件」App → 我的 iPhone → 漫画坞 → updates 里，自签工具可以直接从那儿取。")
            }

        case .failed(let message):
            Section {
                Label("没成功", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("重试") {
                    Task { await updater.check(manual: true) }
                }
                if let url = URL(string: "https://github.com/kar-liang/MangaDock/releases/latest") {
                    Link("在浏览器打开 Release 页", destination: url)
                }
            }
        }
    }
}

// MARK: - 分享面板

private struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
