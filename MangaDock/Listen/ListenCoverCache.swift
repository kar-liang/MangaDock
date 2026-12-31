import Foundation
import SwiftUI

/// ABS 封面缓存：封面 URL 带 token，token 轮换后 URL 会变，
/// 所以缓存 key 用「账号 + 书 id」而不是 URL 本身。
/// 内存 + 磁盘两级（Caches/listen-covers），和漫画封面缓存分开。
final class ListenCoverCache {
    static let shared = ListenCoverCache()

    private let memory = NSCache<NSString, UIImage>()
    private let directory: URL

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("listen-covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        memory.countLimit = 120
    }

    private func key(accountId: String, bookId: String) -> String {
        "\(accountId)-\(bookId)"
    }

    private func fileURL(for key: String) -> URL {
        directory.appendingPathComponent(key)
    }

    func image(accountId: String, bookId: String, url: URL?) async -> UIImage? {
        let key = key(accountId: accountId, bookId: bookId)
        if let cached = memory.object(forKey: key as NSString) {
            return cached
        }
        if let data = try? Data(contentsOf: fileURL(for: key)),
           let image = UIImage(data: data) {
            memory.setObject(image, forKey: key as NSString)
            return image
        }
        guard let url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let image = UIImage(data: data) else { return nil }
        memory.setObject(image, forKey: key as NSString)
        try? data.write(to: fileURL(for: key), options: .atomic)
        return image
    }
}

/// 听书封面视图：加载中/无封面时给占位（书名首字 + 波形）。
struct ListenCoverImage: View {
    let accountId: String
    let bookId: String
    let url: URL?
    var cornerRadius: CGFloat = 8

    @State private var image: UIImage?

    var body: some View {
        // Color.clear 定尺寸、图片 overlay 填充裁切：直接 ZStack 叠
        // scaledToFill 时格子高度被封面原图比例带走，网格里竖图
        // 封面比方图高一截、同行不对齐（Yuan 2026-12-31 截图）
        Color.secondary.opacity(0.15)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "headphones")
                        .foregroundStyle(.secondary)
                }
            }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: bookId) {
            image = await ListenCoverCache.shared.image(
                accountId: accountId, bookId: bookId, url: url)
        }
    }
}
