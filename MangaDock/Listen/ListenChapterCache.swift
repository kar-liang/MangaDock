import AVFoundation
import Foundation

/// 章节音频本地缓存：把当前章（流）的文件下到本地再播。
///
/// 为什么不用转码保定位：远程 MP3 的 seek 靠字节估算（Xing 索引
/// 粒度约 1%），点字幕行会偏几秒且时快时慢；本地文件播放器能逐帧
/// 索引，seek 精确。服务器只多一次文件下载，没有转码的 CPU 开销
/// 和分片 404。缓存放 Caches，系统空间紧张时可被清掉，不丢数据。
enum ListenChapterCache {

    /// 缓存总上限，超了按最久未用淘汰（正在播的和下一章不淘汰）
    static let maxBytes: Int64 = 600 * 1024 * 1024
    /// 单流时长上限：超过两小时的流多半是整本单文件，下不动也不该下
    static let maxCacheableDuration: Double = 7200

    static func isCacheable(duration: Double) -> Bool {
        duration > 0 && duration <= maxCacheableDuration
    }

    /// MIME → 文件扩展名。播放器按扩展名识别格式，给对了最稳；
    /// 不认识的一律 mp3（AVFoundation 对音频会嗅探内容，兜底可播）。
    static func fileExtension(forMimeType mimeType: String?) -> String {
        switch mimeType?.lowercased() {
        case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/aac": return "m4a"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/ogg": return "ogg"
        case "audio/opus": return "opus"
        case "audio/wav", "audio/x-wav": return "wav"
        default: return "mp3"
        }
    }

    static func fileName(accountId: String, bookId: String,
                         streamIndex: Int, fileExtension: String) -> String {
        "\(accountId)-\(bookId)-\(streamIndex).\(fileExtension)"
    }

    static func directory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("listen-chapters", isDirectory: true)
    }

    static func fileURL(accountId: String, bookId: String,
                        streamIndex: Int, fileExtension: String) -> URL {
        directory().appendingPathComponent(
            fileName(accountId: accountId, bookId: bookId,
                     streamIndex: streamIndex, fileExtension: fileExtension))
    }

    /// 已缓存且非空的文件才算数（下载中断留下的空文件不能拿去播）
    static func existingFile(accountId: String, bookId: String,
                             streamIndex: Int, fileExtension: String) -> URL? {
        let url = fileURL(accountId: accountId, bookId: bookId,
                          streamIndex: streamIndex, fileExtension: fileExtension)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
            .int64Value ?? 0
        return size > 0 ? url : nil
    }

    // MARK: - 转封装（MP3 → M4A）

    /// AVPlayer 对 MP3 的 seek 靠 Xing 索引估算字节位置，本地文件
    /// 也一样偏（真机实测：拖进度后字幕时快时慢，连续播放正常）；
    /// M4A 有逐样本表，seek 精确。MP3 缓存下好后转封装成 M4A 再播。
    static func playableExtension(sourceExtension: String) -> String {
        sourceExtension == "mp3" ? "m4a" : sourceExtension
    }

    static func remuxFailedMarkerURL(accountId: String, bookId: String,
                                     streamIndex: Int) -> URL {
        directory().appendingPathComponent(
            fileName(accountId: accountId, bookId: bookId,
                     streamIndex: streamIndex, fileExtension: "noremux"))
    }

    static func hasRemuxFailed(accountId: String, bookId: String, streamIndex: Int) -> Bool {
        FileManager.default.fileExists(
            atPath: remuxFailedMarkerURL(accountId: accountId, bookId: bookId,
                                         streamIndex: streamIndex).path)
    }

    static func markRemuxFailed(accountId: String, bookId: String, streamIndex: Int) {
        let url = remuxFailedMarkerURL(accountId: accountId, bookId: bookId,
                                       streamIndex: streamIndex)
        try? FileManager.default.createDirectory(at: directory(),
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data())
    }

    /// 可直接拿去播的缓存文件：MP3 源要转封装后的 M4A（转封装
    /// 失败时回退 MP3 本地播，总比远程准）；其他格式源文件即可。
    static func playableFile(accountId: String, bookId: String,
                             streamIndex: Int, sourceExtension: String) -> URL? {
        if sourceExtension == "mp3" {
            if let m4a = existingFile(accountId: accountId, bookId: bookId,
                                      streamIndex: streamIndex, fileExtension: "m4a") {
                return m4a
            }
            if hasRemuxFailed(accountId: accountId, bookId: bookId, streamIndex: streamIndex) {
                return existingFile(accountId: accountId, bookId: bookId,
                                    streamIndex: streamIndex, fileExtension: "mp3")
            }
            return nil
        }
        return existingFile(accountId: accountId, bookId: bookId,
                            streamIndex: streamIndex, fileExtension: sourceExtension)
    }

    /// MP3 转封装 M4A：先试直通（不重编码，只建样本表，快且无损），
    /// 不行再 AAC 重编码（有声书人声，码率足够听不出差别）。
    static func remuxToM4A(source: URL, destination: URL) async -> Bool {
        let asset = AVURLAsset(url: source)
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetAppleM4A] {
            guard let session = AVAssetExportSession(asset: asset, presetName: preset)
            else { continue }
            session.outputURL = destination
            session.outputFileType = .m4a
            await session.export()
            if session.status == .completed {
                let size = (try? FileManager.default
                    .attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?
                    .int64Value ?? 0
                if size > 0 { return true }
            }
            try? FileManager.default.removeItem(at: destination)
        }
        return false
    }

    // MARK: - 淘汰

    struct CachedFileInfo: Equatable {
        var name: String
        var size: Int64
        var modified: Date
    }

    /// 纯逻辑：超上限时按修改时间从旧到新挑淘汰名单，keeping 里的不动。
    static func evictionVictims(files: [CachedFileInfo], capBytes: Int64,
                                keeping: Set<String>) -> [String] {
        var total = files.reduce(Int64(0)) { $0 + $1.size }
        guard total > capBytes else { return [] }
        var victims: [String] = []
        for file in files.sorted(by: { $0.modified < $1.modified }) {
            if total <= capBytes { break }
            if keeping.contains(file.name) { continue }
            victims.append(file.name)
            total -= file.size
        }
        return victims
    }

    static func evictIfNeeded(keeping: Set<String>) {
        let dir = directory()
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        let infos: [CachedFileInfo] = names.compactMap { name in
            let attrs = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(name).path)
            guard let size = (attrs?[.size] as? NSNumber)?.int64Value,
                  let modified = attrs?[.modificationDate] as? Date else { return nil }
            return CachedFileInfo(name: name, size: size, modified: modified)
        }
        for victim in evictionVictims(files: infos, capBytes: maxBytes, keeping: keeping) {
            try? fm.removeItem(at: dir.appendingPathComponent(victim))
        }
    }
}
