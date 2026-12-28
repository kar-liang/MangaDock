import SwiftUI
import UIKit

/// 图源入口已并入资源库（3.46），这里只保留已安装源图标组件。

// MARK: - 已安装源图标

/// 已安装源的本地图标（安装时落盘的 icon 文件）。
/// 文件可能不存在（源包没带图标），退回占位图，不报错。
struct AidokuSourceIconView: View {
    let source: InstalledAidokuSource
    var size: CGFloat = 44

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.15)
                    Image(systemName: "puzzlepiece.extension")
                        .font(.system(size: size * 0.45, weight: .light))
                        .foregroundColor(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        // id+版本作任务键：更新源后图标文件变了，要重读
        .task(id: "\(source.id)-\(source.version)") {
            if let url = source.iconURL {
                image = UIImage(contentsOfFile: url.path)
            } else {
                image = nil
            }
        }
    }
}
