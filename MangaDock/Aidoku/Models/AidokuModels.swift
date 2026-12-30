import Foundation

// MARK: - Aidoku 图源数据模型
//
// 字段顺序与 aidoku-rs（MIT）的 Manga / Chapter / Page 结构体一一对应，
// 因为 Postcard 是按字段顺序编码的无模式格式，顺序错了就全错。
// 只保留宿主用得到的字段，但编解码时必须把每个字段都过一遍。

struct AidokuManga: Identifiable, Hashable, Codable {
    var key: String
    var title: String
    var cover: String?
    var artists: [String]?
    var authors: [String]?
    var description: String?
    var url: String?
    var tags: [String]?
    /// 0 未知 / 1 连载中 / 2 已完结 / 3 已取消 / 4 休刊
    var status: Int = 0
    var contentRating: Int = 0
    var viewer: Int = 0
    var updateStrategy: Int = 0
    var nextUpdateTime: Int64?
    var chapters: [AidokuChapter]?

    var id: String { key }

    var statusText: String? {
        switch status {
        case 1: return "连载中"
        case 2: return "已完结"
        case 3: return "已取消"
        case 4: return "休刊"
        default: return nil
        }
    }

    /// 详情合并：源返回的空字段不覆盖列表页已有值。
    /// 包子漫画的详情选择器匹配不到站点的 og 标签，title/author/
    /// description/status 全是空的（探针实测），不合并的话详情页
    /// 标题会变空白。
    func merged(withDetails details: AidokuManga) -> AidokuManga {
        var result = self
        if !details.title.isEmpty { result.title = details.title }
        if let cover = details.cover, !cover.isEmpty { result.cover = cover }
        if let artists = details.artists, artists.contains(where: { !$0.isEmpty }) {
            result.artists = artists
        }
        if let authors = details.authors, authors.contains(where: { !$0.isEmpty }) {
            result.authors = authors
        }
        if let description = details.description, !description.isEmpty {
            result.description = description
        }
        if let url = details.url, !url.isEmpty { result.url = url }
        if let tags = details.tags, !tags.isEmpty { result.tags = tags }
        if details.status != 0 { result.status = details.status }
        if details.contentRating != 0 { result.contentRating = details.contentRating }
        if details.viewer != 0 { result.viewer = details.viewer }
        if let chapters = details.chapters { result.chapters = chapters }
        return result
    }
}

struct AidokuChapter: Identifiable, Hashable, Codable {
    var key: String
    var title: String?
    var chapterNumber: Float?
    var volumeNumber: Float?
    var dateUploaded: Int64?
    var scanlators: [String]?
    var url: String?
    var language: String?
    var thumbnail: String?
    var locked: Bool = false

    var id: String { key }

    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        if let chapterNumber {
            if chapterNumber == chapterNumber.rounded() {
                return "第\(Int(chapterNumber))话"
            }
            return "第\(chapterNumber)话"
        }
        return key
    }
}

enum AidokuPageContent: Hashable, Codable {
    /// 图片 URL + 可选上下文（传给 get_image_request）
    case url(String, [String: String]?)
    case text(String)
    /// 源直接生成的图片（descriptor），MVP 不支持显示
    case image(Int32)
    /// zip 包内图片，MVP 不支持显示
    case zip(String, String)
}

struct AidokuPage: Hashable, Codable {
    var content: AidokuPageContent
    var thumbnail: String?
    var hasDescription: Bool = false
    var description: String?
}

/// 传给源的筛选值。variant 顺序与 aidoku-rs FilterValue 一致：
/// text=0 sort=1 check=2 select=3 multiSelect=4 range=5。
enum AidokuFilterValue: Hashable {
    case text(id: String, value: String)
    case sort(id: String, index: Int32, ascending: Bool)
    case check(id: String, value: Int32)
    case select(id: String, value: String)
    case multiSelect(id: String, included: [String], excluded: [String])
    case range(id: String, from: Float?, to: Float?)
}

enum AidokuError: LocalizedError {
    case message(String)
    case wasmTrap(String)
    case sourceError(String)
    case invalidPackage(String)
    case unsupportedSource(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .wasmTrap(let text): return "图源运行出错：\(text)"
        case .sourceError(let text): return text
        case .invalidPackage(let text): return "图源包无效：\(text)"
        case .unsupportedSource(let text): return text
        case .network(let text): return "网络请求失败：\(text)"
        }
    }
}

// MARK: - P6：Listing / Home / DeepLink 模型
//
// 字段顺序与 aidoku-rs（MIT）structs/home.rs、structs/mod.rs
// 的 Listing、structs/source.rs 的 DeepLinkResult 一一对应。

struct AidokuListing: Hashable, Identifiable {
    var id: String
    var name: String
    /// 0 default / 1 list（ListingKind）
    var kind: Int = 0
}

enum AidokuLinkValue: Hashable {
    case url(String)
    case listing(AidokuListing)
    case manga(AidokuManga)
}

struct AidokuHomeLink: Hashable {
    var title: String
    var subtitle: String?
    var imageURL: String?
    var value: AidokuLinkValue?
}

struct AidokuMangaWithChapter: Hashable {
    var manga: AidokuManga
    var chapter: AidokuChapter
}

struct AidokuFilterItem: Hashable {
    var title: String
    var values: [AidokuFilterValue]?
}

/// HomeComponentValue 的 7 个 variant，顺序照 aidoku-rs：
/// imageScroller=0 bigScroller=1 scroller=2 mangaList=3
/// mangaChapterList=4 filters=5 links=6。
enum AidokuHomeComponentValue: Hashable {
    case imageScroller(links: [AidokuHomeLink],
                       autoScrollInterval: Float?,
                       width: Int32?, height: Int32?)
    case bigScroller(entries: [AidokuManga],
                     autoScrollInterval: Float?)
    case scroller(entries: [AidokuHomeLink],
                  listing: AidokuListing?)
    case mangaList(ranking: Bool, pageSize: Int32?,
                   entries: [AidokuHomeLink],
                   listing: AidokuListing?)
    case mangaChapterList(pageSize: Int32?,
                          entries: [AidokuMangaWithChapter],
                          listing: AidokuListing?)
    case filters([AidokuFilterItem])
    case links([AidokuHomeLink])
}

struct AidokuHomeComponent: Hashable {
    var title: String?
    var subtitle: String?
    var value: AidokuHomeComponentValue
}

struct AidokuHomeLayout: Hashable {
    var components: [AidokuHomeComponent]
}

/// handle_deep_link 的结果。aidoku-rs 手工序列化为三个
/// Option 字段（manga_key / chapter_key / listing），
/// 不是 enum variant 编码，解码见 Postcard.swift。
enum AidokuDeepLinkResult: Hashable {
    case manga(key: String)
    case chapter(mangaKey: String, key: String)
    case listing(AidokuListing)
}
