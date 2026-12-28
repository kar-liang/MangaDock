import SwiftUI

/// 首次启动的引导页：一台服务器都还没配时显示。
///
/// 3.6 之前这里是设置页那套服务器表单（和资源库的添加页功能重叠），
/// 现在只做一件事：让用户选 WebDAV 还是 Komga，然后进统一的添加页。
/// 保存成功后 `store.isConfigured` 变真，RootView 自动切到主界面。
struct FirstRunView: View {
    /// 不配服务器也能用图源：点「图源漫画」跳过引导进主界面。
    /// 标记持久化，之后冷启动不再卡在引导页。
    @AppStorage("mangadock.firstrun.skipped") private var skipped = false
    @State private var addingKind: ServerKind?
    @State private var addingABS = false

    var body: some View {
        VStack(spacing: 28) {
            Spacer()

            VStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 88, height: 88)
                    Image(systemName: "books.vertical.fill")
                        .font(.system(size: 40, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                Text("漫画坞")
                    .font(.largeTitle.weight(.bold))
                Text("连接你的漫画服务器，开始阅读")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 12) {
                ForEach(ServerKind.allCases) { kind in
                    Button {
                        addingKind = kind
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: kind.icon)
                                .font(.system(size: 20, weight: .medium))
                                .frame(width: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(kind.title)
                                    .font(.headline)
                                Text(kind.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(16)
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
            }
            .padding(.horizontal, 20)

            Button {
                addingABS = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "headphones")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Audiobookshelf")
                            .font(.headline)
                        Text("听有声书，进度与服务器同步")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.05), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)

            Button {
                UserDefaults.standard.set(true, forKey: "mangadock.openSourcesOnLaunch")
                skipped = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "globe")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("图源漫画")
                            .font(.headline)
                        Text("不用服务器，添加社区图源直接看")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.05), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)

            Text("漫画和有声书都留在你的服务器上，App 只负责读和听。\n之后可以在「资源库」里继续添加更多服务器。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .sheet(item: $addingKind) { kind in
            AddServerView(kind: kind)
        }
        .sheet(isPresented: $addingABS) {
            ABSAccountFormView { _ in }
        }
    }
}
