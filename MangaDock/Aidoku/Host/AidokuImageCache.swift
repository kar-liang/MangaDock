import CryptoKit
import Foundation

/// 图源图片缓存：内存 + 磁盘两级，全局共享。
///
/// 之前缓存挂在每个 runner 实例上，退出详情页 runner 重建缓存就没了，
/// 封面每次都要重下（网络差时就一直是灰块）。现在落盘到
/// Application Support/Aidoku/image-cache，冷启动也在；
/// 总量超过上限时按修改时间删最旧的。
final class AidokuImageCache: @unchecked Sendable {
    static let shared = AidokuImageCache()

    private let memory = NSCache<NSString, NSData>()
    private let queue = DispatchQueue(label: "aidoku.image-cache")
    private let maxDiskBytes = 300 * 1024 * 1024

    private var directory: URL {
        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aidoku/image-cache", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    init() {
        memory.countLimit = 128
        memory.totalCostLimit = 80 * 1024 * 1024
    }

    func data(forKey key: String) -> Data? {
        if let hit = memory.object(forKey: key as NSString) {
            return hit as Data
        }
        let url = fileURL(forKey: key)
        guard let data = try? Data(contentsOf: url), !data.isEmpty
        else { return nil }
        memory.setObject(data as NSData, forKey: key as NSString,
                         cost: data.count)
        // 摸一下修改时间，LRU 淘汰时算最近用过
        queue.async {
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return data
    }

    func store(_ data: Data, forKey key: String) {
        guard !data.isEmpty else { return }
        memory.setObject(data as NSData, forKey: key as NSString,
                         cost: data.count)
        let url = fileURL(forKey: key)
        queue.async { [maxDiskBytes] in
            try? data.write(to: url, options: .atomic)
            Self.prune(directory: url.deletingLastPathComponent(),
                       maxBytes: maxDiskBytes)
        }
    }

    private func fileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    private static func prune(directory: URL, maxBytes: Int) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey,
                                         .contentModificationDateKey])
        else { return }
        var entries: [(url: URL, size: Int, date: Date)] = files.compactMap {
            let values = try? $0.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard let size = values?.fileSize else { return nil }
            return ($0, size, values?.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > maxBytes else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries {
            if total <= maxBytes { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }
}
