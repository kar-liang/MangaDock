import Foundation

// MARK: - .aix 源包与源列表的 JSON 结构
//
// .aix 是 ZIP，Payload/ 下固定有 source.json + main.wasm + icon.png，
// 可选 filters.json / settings.json。源列表 index.min.json 是
// { name, sources: [...] }，downloadURL/iconURL 可能是相对路径，
// 按列表 URL 解析。

/// source.json 的结构：{ info: {...}, config: {...}, listings: [...] }
struct AidokuSourceManifest: Decodable {
    struct Info: Decodable {
        var id: String
        var name: String
        var version: Int
        var urls: [String]?
        var contentRating: Int?
        var languages: [String]?
        var minAppVersion: String?
    }

    struct Config: Decodable {
        var allowsBaseUrlSelect: Bool?
        var hidesFiltersWhileSearching: Bool?
        var supportsAuthorSearch: Bool?
        var supportsTagSearch: Bool?
    }

    /// source.json 的 listings：源声明的分类列表。
    /// P1 只解析保留（浏览页仍走 search 空查询），
    /// get_manga_list 接入时再用。
    struct Listing: Decodable, Hashable {
        var name: String?
        var kind: String?
    }

    var info: Info
    var config: Config?
    var listings: [Listing]?
}

/// filters.json 的静态筛选器。MVP 只用 select 型；
/// 其他类型（multi-select/sort/check/text/range）先解析保留、二期再做 UI。
struct AidokuStaticFilter: Codable, Identifiable, Hashable {
    var type: String
    var id: String?
    var title: String
    var options: [String]?
    var ids: [String]?

    /// 传给源的 FilterValue id：有 id 用 id，没有用 title
    /// （包子漫画的 filters.json 没有 id 字段，探针验证 title 可用）。
    var filterID: String { id ?? title }

    var identity: String { filterID }
}

/// 源列表 index.min.json 的一条。
struct AidokuIndexEntry: Identifiable, Hashable {
    var id: String
    var name: String
    var version: Int
    var iconURL: String?
    var downloadURL: String
    var languages: [String]?
    var contentRating: Int?
    var baseURL: String?
    var minAppVersion: String?

    /// MVP 宿主只实现了 API 0.7 的接口集。要求更高版本的源
    /// （如 MIWU 的 0.9.0，需要 JS/登录）直接标暂不支持，
    /// 不装进来再报错。
    var isSupported: Bool {
        guard let minAppVersion else { return true }
        return AidokuVersionCompare.isAtMost(minAppVersion, "0.7.99")
    }

    func resolvedDownloadURL(listURL: URL) -> URL? {
        URL(string: downloadURL, relativeTo: listURL)?.absoluteURL
    }

    func resolvedIconURL(listURL: URL) -> URL? {
        guard let iconURL else { return nil }
        return URL(string: iconURL, relativeTo: listURL)?.absoluteURL
    }
}

extension AidokuIndexEntry: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id, name, version, iconURL, downloadURL
        case languages, contentRating, baseURL, minAppVersion
    }
}

struct AidokuSourceIndex: Decodable {
    var name: String?
    var sources: [AidokuIndexEntry]

    static func parse(_ data: Data) throws -> AidokuSourceIndex {
        do {
            return try JSONDecoder().decode(AidokuSourceIndex.self, from: data)
        } catch {
            throw AidokuError.invalidPackage("源列表解析失败：\(error.localizedDescription)")
        }
    }
}

/// 已安装源的记录（持久化到 installed.json）。
struct InstalledAidokuSource: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var version: Int
    var listURLString: String?
    var baseURLString: String?
    var installedAt: Date

    /// 沙箱里的源目录：Application Support/AidokuSources/<id>/
    var directoryURL: URL {
        AidokuPaths.sourceDirectory(id: id)
    }

    var wasmURL: URL { directoryURL.appendingPathComponent("main.wasm") }

    var iconURL: URL? {
        let url = directoryURL.appendingPathComponent("icon.png")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 静态筛选器（filters.json），没有或解析失败返回空。
    var filters: [AidokuStaticFilter] {
        let url = directoryURL.appendingPathComponent("filters.json")
        guard let data = try? Data(contentsOf: url),
              let filters = try? JSONDecoder().decode(
                [AidokuStaticFilter].self, from: data)
        else { return [] }
        return filters
    }

    /// 静态设置项（settings.json），没有或解析失败返回空。
    var settings: [AidokuSettingItem] {
        let url = directoryURL.appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: url) else { return [] }
        return AidokuSettingItem.parse(data)
    }

    /// 安装时落盘的 source.json（老版本安装的源没有这个文件，
    /// 返回 nil，调用方按无 manifest 处理）。
    var manifest: AidokuSourceManifest? {
        let url = directoryURL.appendingPathComponent("source.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(
            AidokuSourceManifest.self, from: data)
    }
}

enum AidokuPaths {
    static var rootDirectory: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("AidokuSources", isDirectory: true)
    }

    static func sourceDirectory(id: String) -> URL {
        // id 来自第三方源列表，进路径前先清洗，防止 ../ 穿越。
        let safe = id.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar)
                || scalar == "." || scalar == "-" || scalar == "_" {
                return Character(scalar)
            }
            return "_"
        }
        return rootDirectory.appendingPathComponent(
            String(safe), isDirectory: true)
    }
}

enum AidokuVersionCompare {
    /// "0.7.1" <= "0.7.99" 这类点分版本比较，缺段按 0。
    static func isAtMost(_ version: String, _ limit: String) -> Bool {
        let lhs = version.split(separator: ".").map { Int($0) ?? 0 }
        let rhs = limit.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left < right }
        }
        return true
    }
}

// MARK: - .aix 解包校验

enum AidokuPackage {
    static let maxPackageBytes = 20 * 1024 * 1024
    static let maxWasmBytes = 16 * 1024 * 1024
    static let maxEntryCount = 64

    struct Contents {
        var manifest: AidokuSourceManifest
        var manifestData: Data
        var wasm: Data
        var icon: Data?
        var filters: Data?
        var settings: Data?
    }

    /// 从 .aix 字节里取出需要的四个文件并校验。
    /// 只认 Payload/ 下的固定文件名，条目名里带 ../ 的一律拒绝，
    /// 不把任何条目按原名写盘（写盘名由宿主决定），从根上防穿越。
    static func extract(from data: Data, expectedID: String) throws -> Contents {
        guard data.count <= maxPackageBytes else {
            throw AidokuError.invalidPackage("源包超过 20MB 上限")
        }
        let archive: ZipArchive
        do {
            archive = try ZipArchive(data: data)
        } catch {
            throw AidokuError.invalidPackage("不是有效的 .aix（ZIP）文件")
        }
        guard archive.entries.count <= maxEntryCount else {
            throw AidokuError.invalidPackage("源包条目过多")
        }

        func entryData(_ name: String) throws -> Data? {
            guard let entry = archive.entries.first(where: { $0.name == name })
            else { return nil }
            return try archive.data(for: entry)
        }

        // 查全部条目名（含 junk 过滤吞掉的）：../evil 这类名字
        // 不在 entries 里，只查 entries 会漏。
        for name in archive.allEntryNames {
            if name.contains("..") || name.hasPrefix("/") {
                throw AidokuError.invalidPackage("源包包含非法路径")
            }
        }

        guard let manifestData = try entryData("Payload/source.json") else {
            throw AidokuError.invalidPackage("缺少 Payload/source.json")
        }
        let manifest: AidokuSourceManifest
        do {
            manifest = try JSONDecoder().decode(
                AidokuSourceManifest.self, from: manifestData)
        } catch {
            throw AidokuError.invalidPackage(
                "source.json 解析失败：\(error.localizedDescription)")
        }
        guard manifest.info.id == expectedID else {
            throw AidokuError.invalidPackage(
                "源 id 不一致（列表 \(expectedID)，包内 \(manifest.info.id)）")
        }
        if let minVersion = manifest.info.minAppVersion,
           !AidokuVersionCompare.isAtMost(minVersion, "0.7.99") {
            throw AidokuError.unsupportedSource(
                "这个源需要 Aidoku API \(minVersion)，当前宿主只支持 0.7，暂不支持")
        }

        guard let wasm = try entryData("Payload/main.wasm"), !wasm.isEmpty else {
            throw AidokuError.invalidPackage("缺少 Payload/main.wasm")
        }
        guard wasm.count <= maxWasmBytes else {
            throw AidokuError.invalidPackage("main.wasm 超过 16MB 上限")
        }
        // WASM 魔数 \0asm，挡掉把别的二进制塞进来的包
        guard wasm.count > 4, wasm[0] == 0x00, wasm[1] == 0x61,
              wasm[2] == 0x73, wasm[3] == 0x6D else {
            throw AidokuError.invalidPackage("main.wasm 不是有效的 WebAssembly")
        }

        return Contents(manifest: manifest,
                        manifestData: manifestData,
                        wasm: wasm,
                        icon: try entryData("Payload/icon.png"),
                        filters: try entryData("Payload/filters.json"),
                        settings: try entryData("Payload/settings.json"))
    }
}
