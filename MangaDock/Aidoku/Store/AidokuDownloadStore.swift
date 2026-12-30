import Foundation
import CryptoKit

/// 图源章节下载：整章页图落盘，阅读时本地优先，断网可读。
/// 目录：Application Support/Aidoku/downloads/<hash>/，页文件 0001.img…
/// manifest.json 记录来源与页数，完整才算下载完成。
@MainActor
final class AidokuDownloadStore: ObservableObject {
    static let shared = AidokuDownloadStore()

    @Published private(set) var downloaded: Set<String> = []
    @Published private(set) var downloading: [String: Double] = [:]

    private let root: URL

    private init() {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = base.appendingPathComponent(
            "Aidoku/downloads", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        refreshIndex()
    }

    static func key(sourceID: String, mangaKey: String,
                    chapterKey: String) -> String {
        "\(sourceID)|\(mangaKey)|\(chapterKey)"
    }

    private func folder(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(name, isDirectory: true)
    }

    private func refreshIndex() {
        var found: Set<String> = []
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            let manifest = dir.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifest),
                  let json = try? JSONSerialization.jsonObject(
                    with: data) as? [String: Any],
                  let key = json["key"] as? String,
                  (json["complete"] as? Bool) == true else { continue }
            found.insert(key)
        }
        downloaded = found
    }

    func isDownloaded(sourceID: String, mangaKey: String,
                      chapterKey: String) -> Bool {
        downloaded.contains(Self.key(sourceID: sourceID,
                                     mangaKey: mangaKey,
                                     chapterKey: chapterKey))
    }

    func progress(sourceID: String, mangaKey: String,
                  chapterKey: String) -> Double? {
        downloading[Self.key(sourceID: sourceID, mangaKey: mangaKey,
                             chapterKey: chapterKey)]
    }

    /// 已下载章节的本地页文件（按页序），没有返回 nil。
    func localPages(sourceID: String, mangaKey: String,
                    chapterKey: String) -> [URL]? {
        let key = Self.key(sourceID: sourceID, mangaKey: mangaKey,
                           chapterKey: chapterKey)
        guard downloaded.contains(key) else { return nil }
        let dir = folder(for: key)
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "img" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return files.isEmpty ? nil : files
    }

    func download(sourceID: String, manga: AidokuManga,
                  chapter: AidokuChapter,
                  runner: AidokuSourceRunner) async {
        let key = Self.key(sourceID: sourceID, mangaKey: manga.key,
                           chapterKey: chapter.key)
        guard !downloaded.contains(key), downloading[key] == nil
        else { return }
        downloading[key] = 0
        defer { downloading[key] = nil }
        do {
            let pages = try await runner.pageList(manga: manga,
                                                  chapter: chapter)
            let urls: [(String, [String: String]?)] = pages.compactMap {
                if case .url(let url, let context) = $0.content {
                    return (url, context)
                }
                return nil
            }
            guard urls.count == pages.count, !urls.isEmpty else {
                AppLog.warn(.aidoku, "下载跳过：含非 URL 页 \(chapter.displayTitle)")
                return
            }
            let dir = folder(for: key)
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            for (index, entry) in urls.enumerated() {
                let data = try await runner.fetchImage(
                    urlString: entry.0, context: entry.1)
                let file = dir.appendingPathComponent(
                    String(format: "%04d.img", index + 1))
                try data.write(to: file, options: .atomic)
                downloading[key] = Double(index + 1) / Double(urls.count)
            }
            let manifest: [String: Any] = [
                "key": key, "complete": true,
                "title": "\(manga.title) \(chapter.displayTitle)",
                "pages": urls.count,
            ]
            let data = try JSONSerialization.data(withJSONObject: manifest)
            try data.write(to: dir.appendingPathComponent("manifest.json"),
                           options: .atomic)
            downloaded.insert(key)
            AppLog.info(.aidoku,
                        "下载完成 \(manga.title) \(chapter.displayTitle) \(urls.count) 页")
        } catch {
            AppLog.warn(.aidoku,
                        "下载失败 \(chapter.displayTitle)：\(error.localizedDescription)")
        }
    }

    /// 已下载总占用（字节）。
    var totalBytes: Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        if let enumerator = fm.enumerator(
            at: root, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let file as URL in enumerator {
                total += Int64(
                    (try? file.resourceValues(
                        forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return total
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        downloaded = []
    }

    func delete(sourceID: String, mangaKey: String, chapterKey: String) {
        let key = Self.key(sourceID: sourceID, mangaKey: mangaKey,
                           chapterKey: chapterKey)
        try? FileManager.default.removeItem(at: folder(for: key))
        downloaded.remove(key)
    }
}

/// 本地下载页源：直接读文件。
final class AidokuLocalComicSource: ComicPageSource {
    private let files: [URL]
    let pageCount: Int

    init(files: [URL]) {
        self.files = files
        self.pageCount = files.count
    }

    func pageData(at index: Int) async throws -> Data {
        guard files.indices.contains(index) else {
            throw AidokuError.message("页面不存在")
        }
        return try Data(contentsOf: files[index])
    }
}
