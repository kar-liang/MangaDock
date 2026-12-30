import Foundation
import CryptoKit

/// 图源章节下载：打包成 CBZ 放 Documents/图源下载/（文件 App 可见，
/// 命名「漫画名-章节名.cbz」），索引存 Application Support。
/// 阅读时解包到 Caches 本地优先，断网可读。旧散图目录自动迁移。
@MainActor
final class AidokuDownloadStore: ObservableObject {
    static let shared = AidokuDownloadStore()

    struct Record: Codable, Identifiable {
        var key: String
        var title: String
        var fileName: String
        var manga: String?
        var pages: Int
        var bytes: Int64
        var id: String { key }
    }

    @Published private(set) var records: [Record] = []
    @Published private(set) var downloading: [String: Double] = [:]

    var downloaded: Set<String> { Set(records.map(\.key)) }
    var totalBytes: Int64 { records.reduce(0) { $0 + $1.bytes } }

    private let folder: URL
    private let indexURL: URL
    private let legacyRoot: URL

    private init() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory,
                           in: .userDomainMask)[0]
        folder = docs.appendingPathComponent("图源下载",
                                             isDirectory: true)
        let support = fm.urls(for: .applicationSupportDirectory,
                              in: .userDomainMask)[0]
        indexURL = support.appendingPathComponent(
            "Aidoku/downloads-index.json")
        legacyRoot = support.appendingPathComponent(
            "Aidoku/downloads", isDirectory: true)
        try? fm.createDirectory(at: folder,
                                withIntermediateDirectories: true)
        try? fm.createDirectory(
            at: indexURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder().decode(
               [Record].self, from: data) {
            records = list.filter { record in
                fm.fileExists(atPath: folder.appendingPathComponent(
                    record.fileName).path)
                    || (record.manga.map { manga in
                        fm.fileExists(atPath: folder
                            .appendingPathComponent(
                                Self.sanitized(manga), isDirectory: true)
                            .appendingPathComponent(record.fileName).path)
                    } ?? false)
            }
        }
        migrateLegacy()
        regroupFlatFiles()
    }

    /// 已下载的平铺 CBZ 按漫画名归入子文件夹。
    private func regroupFlatFiles() {
        let fm = FileManager.default
        var changed = false
        for index in records.indices where records[index].manga == nil {
            let title = records[index].title
            let manga = title.split(separator: "-").first
                .map(String.init) ?? title
            let dir = folder.appendingPathComponent(
                Self.sanitized(manga), isDirectory: true)
            try? fm.createDirectory(at: dir,
                                    withIntermediateDirectories: true)
            let from = folder.appendingPathComponent(
                records[index].fileName)
            let to = dir.appendingPathComponent(
                records[index].fileName)
            if fm.fileExists(atPath: from.path),
               (try? fm.moveItem(at: from, to: to)) != nil {
                records[index].manga = manga
                changed = true
            }
        }
        if changed { saveIndex() }
    }

    static func key(sourceID: String, mangaKey: String,
                    chapterKey: String) -> String {
        "\(sourceID)|\(mangaKey)|\(chapterKey)"
    }

    private func fileURL(for record: Record) -> URL {
        if let manga = record.manga {
            return folder.appendingPathComponent(
                Self.sanitized(manga), isDirectory: true)
                .appendingPathComponent(record.fileName)
        }
        return folder.appendingPathComponent(record.fileName)
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    private static func sanitized(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let cleaned = name.components(separatedBy: bad)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "未命名" : cleaned
    }

    /// 旧散图目录（hash 文件夹 + manifest）转 CBZ。
    private func migrateLegacy() {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(
            at: legacyRoot, includingPropertiesForKeys: nil)) ?? []
        var changed = false
        for dir in dirs {
            guard let data = try? Data(contentsOf: dir
                    .appendingPathComponent("manifest.json")),
                  let json = try? JSONSerialization.jsonObject(
                      with: data) as? [String: Any],
                  let key = json["key"] as? String,
                  (json["complete"] as? Bool) == true,
                  !downloaded.contains(key) else { continue }
            let title = (json["title"] as? String) ?? "未命名"
            let files = ((try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "img" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            guard !files.isEmpty else { continue }
            let pages = files.compactMap { try? Data(contentsOf: $0) }
            guard pages.count == files.count,
                  let record = try? writeCBZ(
                      key: key, title: title, pages: pages)
            else { continue }
            records.insert(record, at: 0)
            changed = true
        }
        if changed {
            saveIndex()
            try? fm.removeItem(at: legacyRoot)
            AppLog.info(.aidoku, "旧图源下载已迁移为 CBZ")
        }
    }

    private func writeCBZ(key: String, title: String,
                          manga: String? = nil,
                          pages: [Data]) throws -> Record {
        let base = Self.sanitized(title)
        let dir = manga.map {
            folder.appendingPathComponent(Self.sanitized($0),
                                          isDirectory: true)
        } ?? folder
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        var fileName = "\(base).cbz"
        var suffix = 2
        while FileManager.default.fileExists(
            atPath: dir.appendingPathComponent(fileName).path),
              !records.contains(where: { $0.fileName == fileName
                                         && $0.key == key }) {
            fileName = "\(base) (\(suffix)).cbz"
            suffix += 1
        }
        let data = Self.zipStored(pages: pages)
        try data.write(to: dir.appendingPathComponent(fileName),
                       options: .atomic)
        return Record(key: key, title: title, fileName: fileName,
                      manga: manga, pages: pages.count,
                      bytes: Int64(data.count))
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

    /// 已下载章节的本地页文件（解包到 Caches），没有返回 nil。
    func localPages(sourceID: String, mangaKey: String,
                    chapterKey: String) -> [URL]? {
        let key = Self.key(sourceID: sourceID, mangaKey: mangaKey,
                           chapterKey: chapterKey)
        guard let record = records.first(where: { $0.key == key })
        else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        let cache = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AidokuDownloads/\(name)",
                                    isDirectory: true)
        let existing = ((try? FileManager.default
            .contentsOfDirectory(at: cache,
                                 includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "img" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if existing.count == record.pages { return existing }
        guard let archive = try? ZipArchive(
            fileURL: fileURL(for: record))
        else { return nil }
        try? FileManager.default.createDirectory(
            at: cache, withIntermediateDirectories: true)
        var files: [URL] = []
        for (index, entry) in archive.entries
            .sorted(by: { $0.name < $1.name }).enumerated() {
            guard let data = try? archive.data(for: entry)
            else { return nil }
            let file = cache.appendingPathComponent(
                String(format: "%04d.img", index + 1))
            try? data.write(to: file, options: .atomic)
            files.append(file)
        }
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
            var datas: [Data] = []
            for (index, entry) in urls.enumerated() {
                datas.append(try await runner.fetchImage(
                    urlString: entry.0, context: entry.1))
                downloading[key] = Double(index + 1) / Double(urls.count)
            }
            let title = "\(manga.title)-\(chapter.displayTitle)"
            let record = try writeCBZ(key: key, title: title,
                                      manga: manga.title,
                                      pages: datas)
            records.insert(record, at: 0)
            saveIndex()
            AppLog.info(.aidoku,
                        "下载完成 \(title) \(datas.count) 页")
        } catch {
            AppLog.warn(.aidoku,
                        "下载失败 \(chapter.displayTitle)：\(error.localizedDescription)")
        }
    }

    func removeAll() {
        for record in records {
            try? FileManager.default.removeItem(
                at: fileURL(for: record))
        }
        records = []
        saveIndex()
    }

    func delete(record: Record) {
        try? FileManager.default.removeItem(
            at: fileURL(for: record))
        records.removeAll { $0.key == record.key }
        saveIndex()
    }

    func delete(sourceID: String, mangaKey: String,
                chapterKey: String) {
        let key = Self.key(sourceID: sourceID, mangaKey: mangaKey,
                           chapterKey: chapterKey)
        if let record = records.first(where: { $0.key == key }) {
            delete(record: record)
        }
    }

    // MARK: ZIP（stored，无压缩，图片本身已压缩）

    private static func zipStored(pages: [Data]) -> Data {
        var out = Data()
        var central = Data()
        func u16(_ value: UInt16) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        func u32(_ value: UInt32) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        for (index, page) in pages.enumerated() {
            let name = Data(String(format: "%04d.jpg",
                                   index + 1).utf8)
            let crc = crc32(page)
            let offset = UInt32(out.count)
            var local = Data()
            local += u32(0x04034b50) + u16(20) + u16(0x0800)
            local += u16(0) + u16(0) + u16(0)
            local += u32(crc) + u32(UInt32(page.count))
            local += u32(UInt32(page.count))
            local += u16(UInt16(name.count)) + u16(0)
            local += name
            out += local + page
            var entry = Data()
            entry += u32(0x02014b50) + u16(20) + u16(20)
            entry += u16(0x0800) + u16(0) + u16(0) + u16(0)
            entry += u32(crc) + u32(UInt32(page.count))
            entry += u32(UInt32(page.count))
            entry += u16(UInt16(name.count))
            entry += u16(0) + u16(0) + u16(0) + u16(0)
            entry += u32(0) + u32(offset)
            entry += name
            central += entry
        }
        let centralOffset = UInt32(out.count)
        out += central
        var end = Data()
        end += u32(0x06054b50) + u16(0) + u16(0)
        end += u16(UInt16(pages.count)) + u16(UInt16(pages.count))
        end += u32(UInt32(central.count)) + u32(centralOffset)
        end += u16(0)
        out += end
        return out
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var table: [UInt32] = []
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = c & 1 == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1
            }
            table.append(c)
        }
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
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
