import CryptoKit
import Foundation

/// 图源结构化数据磁盘缓存：详情+章节列表、章节页列表、浏览/搜索结果。
///
/// 之前这些全靠每次进页面现拉，网络一差就白屏转圈。策略：
/// - 详情+章节：先渲染缓存，后台刷新（调用方配合），刷新成功覆盖缓存；
/// - 页列表：24 小时内直接用缓存（页图 URL 可能带签名过期，不宜太久），
///   过期现拉，失败退回旧缓存；
/// - 浏览/搜索：10 分钟内用缓存，下拉刷新强制现拉。
final class AidokuDataCache: @unchecked Sendable {
    static let shared = AidokuDataCache()

    private struct Envelope<T: Codable>: Codable {
        var fetchedAt: Date
        var value: T
    }

    private let queue = DispatchQueue(label: "aidoku.data-cache")

    private var directory: URL {
        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aidoku/data-cache", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    func read<T: Codable>(_ type: T.Type, key: String,
                          maxAge: TimeInterval?) -> T? {
        let url = fileURL(forKey: key)
        guard let data = try? Data(contentsOf: url),
              let envelope = try? JSONDecoder().decode(
                  Envelope<T>.self, from: data)
        else { return nil }
        if let maxAge, Date().timeIntervalSince(envelope.fetchedAt) > maxAge {
            return nil
        }
        return envelope.value
    }

    /// 不看时效读（刷新失败时退回旧数据用）。
    func readStale<T: Codable>(_ type: T.Type, key: String) -> T? {
        read(type, key: key, maxAge: nil)
    }

    func write<T: Codable>(_ value: T, key: String) {
        let envelope = Envelope(fetchedAt: Date(), value: value)
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        let url = fileURL(forKey: key)
        queue.async {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func fileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }
}
