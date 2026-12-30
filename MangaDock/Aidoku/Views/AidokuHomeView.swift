import SwiftUI
import UIKit

// P6 已移除，仅保留源图标组件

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

// MARK: - P6：源首页（get_home）

/// 源首页：渲染 get_home 返回的组件。源没实现 Home trait
/// 时明说未提供，不假装空白。漫画条目点进详情，
/// listing 点进 listing 浏览，url 外链打开。