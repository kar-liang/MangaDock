import Foundation

/// Audiobookshelf 的数据模型。字段形状全部按 2026-12-11 在 2.37.1 上的
/// 本地探针实测写（报告在 XMGO 工程的 ABS-PROBE-2.37.1.md）。
///
/// 最容易踩的一点：**列表和详情的 metadata 不是一个形状**——列表里
/// 作者是扁平字符串 `authorName`，详情里是数组 `authors[]`。所以列表项
/// 和详情是两套模型，不能共用。

// MARK: - 书库

struct ABSLibrary: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let mediaType: String
    let displayOrder: Int?

    var isBookLibrary: Bool { mediaType == "book" }
}

struct ABSLibrariesResponse: Decodable {
    let libraries: [ABSLibrary]
}

// MARK: - 书（列表形状）

struct ABSBookListItem: Codable, Identifiable, Hashable {
    let id: String
    let libraryId: String
    let media: Media
    let addedAt: Int64?
    let updatedAt: Int64?
    /// 只有 items-in-progress 返回带这个（毫秒时间戳）
    let progressLastUpdate: Int64?

    struct Media: Codable, Hashable {
        let metadata: Metadata
        let coverPath: String?
        let duration: Double?
        let numChapters: Int?
        let numAudioFiles: Int?
        let size: Int64?
    }

    struct Metadata: Codable, Hashable {
        let title: String
        let subtitle: String?
        let authorName: String?
        let narratorName: String?
        let seriesName: String?
        let publishedYear: String?
        let description: String?

        enum CodingKeys: String, CodingKey {
            case title, subtitle, authorName, narratorName, seriesName, publishedYear, description
        }

        init(title: String, subtitle: String?, authorName: String?,
             narratorName: String?, seriesName: String?,
             publishedYear: String?, description: String?) {
            self.title = title
            self.subtitle = subtitle
            self.authorName = authorName
            self.narratorName = narratorName
            self.seriesName = seriesName
            self.publishedYear = publishedYear
            self.description = description
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未命名"
            subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
            authorName = try c.decodeIfPresent(String.self, forKey: .authorName)
            narratorName = try c.decodeIfPresent(String.self, forKey: .narratorName)
            seriesName = try c.decodeIfPresent(String.self, forKey: .seriesName)
            publishedYear = try c.decodeFlexibleString(forKey: .publishedYear)
            description = try c.decodeIfPresent(String.self, forKey: .description)
        }
    }

    var title: String { media.metadata.title }
    var authorName: String { (media.metadata.authorName ?? "").trimmingCharacters(in: .whitespaces) }
    var narratorName: String { (media.metadata.narratorName ?? "").trimmingCharacters(in: .whitespaces) }
    var hasCover: Bool { media.coverPath != nil }
}

struct ABSItemsResponse: Decodable {
    let results: [ABSBookListItem]
    let total: Int
}

struct ABSItemsInProgressResponse: Decodable {
    let libraryItems: [ABSBookListItem]
}

// MARK: - 书（详情形状）

struct ABSBookDetail: Decodable, Identifiable, Hashable {
    let id: String
    let libraryId: String
    let media: Media
    /// 书文件夹里的全部文件（含封面、字幕等附属文件），字幕靠它找
    let libraryFiles: [LibraryFile]

    enum CodingKeys: String, CodingKey {
        case id, libraryId, media, libraryFiles
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        libraryId = try c.decodeIfPresent(String.self, forKey: .libraryId) ?? ""
        media = try c.decode(Media.self, forKey: .media)
        libraryFiles = try c.decodeIfPresent([LibraryFile].self, forKey: .libraryFiles) ?? []
    }

    struct LibraryFile: Decodable, Hashable {
        let ino: String
        let filename: String
        let ext: String
        let isSupplementary: Bool

        enum CodingKeys: String, CodingKey {
            case ino, metadata, isSupplementary
        }

        enum MetadataKeys: String, CodingKey {
            case filename, ext
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ino = try c.decodeIfPresent(String.self, forKey: .ino) ?? ""
            isSupplementary = try c.decodeIfPresent(Bool.self, forKey: .isSupplementary) ?? false
            if let meta = try? c.nestedContainer(keyedBy: MetadataKeys.self, forKey: .metadata) {
                filename = try meta.decodeIfPresent(String.self, forKey: .filename) ?? ""
                ext = try meta.decodeIfPresent(String.self, forKey: .ext) ?? ""
            } else {
                filename = ""
                ext = ""
            }
        }
    }

    struct Media: Decodable, Hashable {
        let metadata: Metadata
        let coverPath: String?
        let duration: Double?
        let chapters: [ABSChapter]
        let audioFiles: [AudioFile]

        enum CodingKeys: String, CodingKey {
            case metadata, coverPath, duration, chapters, audioFiles
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            metadata = try c.decode(Metadata.self, forKey: .metadata)
            coverPath = try c.decodeIfPresent(String.self, forKey: .coverPath)
            duration = try c.decodeIfPresent(Double.self, forKey: .duration)
            chapters = try c.decodeIfPresent([ABSChapter].self, forKey: .chapters) ?? []
            audioFiles = try c.decodeIfPresent([AudioFile].self, forKey: .audioFiles) ?? []
        }
    }

    struct Metadata: Decodable, Hashable {
        let title: String
        let subtitle: String?
        let description: String?
        let authors: [Named]
        /// ABS 的演播者是**字符串数组**（和作者的 {id,name} 对象数组不同）。
        /// 探针书的 narrators 全是空数组，空数组两种形状都能解，
        /// 这个坑是 Yuan 真机点开有演播者的书才爆出来的（3.8 修）。
        let narrators: [String]
        let series: [SeriesRef]
        let genres: [String]
        let publisher: String?
        let publishedYear: String?
        let language: String?

        enum CodingKeys: String, CodingKey {
            case title, subtitle, description, authors, narrators, series
            case genres, publisher, publishedYear, language
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未命名"
            subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
            description = try c.decodeIfPresent(String.self, forKey: .description)
            authors = try c.decodeIfPresent([Named].self, forKey: .authors) ?? []
            // 主形状是字符串数组；个别版本/插件也可能给对象数组，两种都收
            if let names = try? c.decodeIfPresent([String].self, forKey: .narrators) {
                narrators = names ?? []
            } else if let named = try? c.decodeIfPresent([Named].self, forKey: .narrators) {
                narrators = (named ?? []).map(\.name)
            } else {
                narrators = []
            }
            series = try c.decodeIfPresent([SeriesRef].self, forKey: .series) ?? []
            genres = try c.decodeIfPresent([String].self, forKey: .genres) ?? []
            publisher = try c.decodeIfPresent(String.self, forKey: .publisher)
            publishedYear = try c.decodeFlexibleString(forKey: .publishedYear)
            language = try c.decodeIfPresent(String.self, forKey: .language)
        }
    }

    struct Named: Decodable, Hashable {
        let id: String
        let name: String

        enum CodingKeys: String, CodingKey { case id, name }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
            id = try c.decodeIfPresent(String.self, forKey: .id) ?? name
        }
    }

    struct SeriesRef: Decodable, Hashable {
        let id: String
        let name: String
        let sequence: String?

        enum CodingKeys: String, CodingKey { case id, name, sequence }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
            id = try c.decodeIfPresent(String.self, forKey: .id) ?? name
            sequence = try c.decodeFlexibleString(forKey: .sequence)
        }
    }

    struct AudioFile: Decodable, Hashable {
        let index: Int
        let ino: String
        let duration: Double?
        let mimeType: String?
        let codec: String?
        /// 文件名（字幕按同名匹配用）
        let filename: String
        /// 音频标签里内嵌的歌词/字幕文本（有才有，作字幕兜底来源）
        let embeddedLyrics: String?

        enum CodingKeys: String, CodingKey {
            case index, ino, duration, mimeType, codec, metadata, metaTags
        }

        enum MetadataKeys: String, CodingKey { case filename }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            index = try c.decodeIfPresent(Int.self, forKey: .index) ?? 0
            ino = try c.decodeIfPresent(String.self, forKey: .ino) ?? ""
            duration = try c.decodeIfPresent(Double.self, forKey: .duration)
            mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType)
            codec = try c.decodeIfPresent(String.self, forKey: .codec)
            if let meta = try? c.nestedContainer(keyedBy: MetadataKeys.self, forKey: .metadata) {
                filename = try meta.decodeIfPresent(String.self, forKey: .filename) ?? ""
            } else {
                filename = ""
            }
            let tags = (try? c.decodeIfPresent([String: String].self, forKey: .metaTags)) ?? nil
            embeddedLyrics = tags?.first {
                $0.key.lowercased().contains("lyric") && !$0.value.isEmpty
            }?.value
        }
    }

    var title: String { media.metadata.title }
    var authorText: String { media.metadata.authors.map(\.name).joined(separator: "、") }
    var narratorText: String { media.metadata.narrators.joined(separator: "、") }
    var hasCover: Bool { media.coverPath != nil }
    /// 总时长：服务器偶尔给 0（未算好），用章节时长求和兜底
    var totalDuration: Double {
        max(media.duration ?? 0, media.chapters.reduce(0) { $0 + $1.duration })
    }
}

/// 章节：start/end 是整本时间轴上的秒。id 是从 0 起的序号，不是稳定主键，
/// 不要拿它当身份用（队列身份靠下标 + 书 id）。
struct ABSChapter: Decodable, Hashable, Identifiable {
    let id: Int
    let start: Double
    let end: Double
    let title: String

    var duration: Double { max(0, end - start) }

    enum CodingKeys: String, CodingKey { case id, start, end, title }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(Int.self, forKey: .id) ?? 0
        start = try c.decodeIfPresent(Double.self, forKey: .start) ?? 0
        end = try c.decodeIfPresent(Double.self, forKey: .end) ?? start
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
    }

    init(id: Int, start: Double, end: Double, title: String) {
        self.id = id
        self.start = start
        self.end = end
        self.title = title
    }
}

/// ABS 有些字段在不同版本/来源下时而是字符串、时而是数字
/// （publishedYear、series.sequence），统一按字符串收。
extension KeyedDecodingContainer {
    func decodeFlexibleString(forKey key: Key) throws -> String? {
        if let s = try? decodeIfPresent(String.self, forKey: key) { return s }
        if let n = try? decodeIfPresent(Double.self, forKey: key) {
            return n == n.rounded() ? String(Int(n)) : String(n)
        }
        return nil
    }
}

// MARK: - 搜索

struct ABSSearchResponse: Decodable {
    struct BookHit: Decodable {
        let libraryItem: ABSBookDetail
    }
    let book: [BookHit]
}

// MARK: - 播放会话

struct ABSPlaySession: Decodable {
    let id: String
    let libraryItemId: String
    /// 0 = 直链，2 = 转码（HLS）
    let playMethod: Int
    let duration: Double
    let currentTime: Double
    let startTime: Double
    let audioTracks: [AudioTrack]
    let chapters: [ABSChapter]

    struct AudioTrack: Decodable, Hashable {
        let index: Int
        let startOffset: Double
        let duration: Double
        let title: String?
        let contentUrl: String
        let mimeType: String?
    }

    var isTranscoded: Bool { playMethod == 2 }
}

// MARK: - 进度

struct ABSProgress: Codable, Hashable {
    let libraryItemId: String
    let duration: Double
    let progress: Double
    let currentTime: Double
    let isFinished: Bool
    let lastUpdate: Int64?
}

// MARK: - 用户 / 登录

struct ABSUser: Decodable {
    let id: String
    let username: String
    /// 旧版长期 token，播流/封面 URL 拼 ?token= 靠它
    let token: String?
    let accessToken: String?
    let refreshToken: String?
    let mediaProgress: [ABSProgress]?
}

struct ABSLoginResponse: Decodable {
    let user: ABSUser
}

struct ABSRefreshResponse: Decodable {
    let user: ABSUser
}

struct ABSStatusResponse: Decodable {
    let app: String
    let serverVersion: String
    let isInit: Bool
}

// MARK: - 断点口径

enum ABSResume {
    /// 开播位置：探针里出现过一次 play 返回 currentTime=0 但服务端明明
    /// 存了 45 秒进度的异常，所以取 play 与服务端进度的较大者；
    /// 已听完的书服务端进度是满格，但语义是「从头听」，必须回 0。
    static func startTime(playCurrentTime: Double, serverProgress: ABSProgress?) -> Double {
        if let serverProgress, serverProgress.isFinished { return 0 }
        return max(0, max(playCurrentTime, serverProgress?.currentTime ?? 0))
    }
}
