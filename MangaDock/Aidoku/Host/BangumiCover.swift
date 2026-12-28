import Foundation

/// Bangumi (bgm.tv) 封面/简介兜底。
///
/// 图源封面 CDN 在部分网络下直连不通（包子 static-tw.baozimh.com
/// 不开代理就加载不出），且有些源详情字段本身是空的。封面加载失败
/// 或详情简介为空时，按标题去 Bangumi 搜漫画条目（type=1 书籍），
/// 拿封面和简介补上。结果按标题缓存到本地，搜不到也记一笔，
/// 避免每次打开都重复请求。只做兜底，不覆盖源自己的数据。
actor BangumiCover {
    static let shared = BangumiCover()

    struct Entry: Codable {
        var cover: String?
        var summary: String?
    }

    private var cache: [String: Entry] = [:]
    private var loaded = false

    private var cacheURL: URL {
        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aidoku", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("bangumi-cache.json")
    }

    func entry(title: String) async -> Entry? {
        let key = title.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        loadIfNeeded()
        if let hit = cache[key] { return hit }
        guard let fetched = await search(title: key) else { return nil }
        cache[key] = fetched
        save()
        return fetched
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: cacheURL),
           let decoded = try? JSONDecoder().decode(
               [String: Entry].self, from: data) {
            cache = decoded
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(cache) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    private struct SearchResponse: Decodable {
        struct Subject: Decodable {
            var name: String?
            var nameCN: String?
            var summary: String?
            var images: Images?
            enum CodingKeys: String, CodingKey {
                case name, summary, images
                case nameCN = "name_cn"
            }
        }
        struct Images: Decodable {
            var large: String?
            var common: String?
        }
        var data: [Subject]
    }

    /// 搜不到返回空 Entry（记缓存）；网络失败返回 nil（不记，下次重试）。
    private func search(title: String) async -> Entry? {
        guard let url = URL(string: "https://api.bgm.tv/v0/search/subjects")
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("kar-liang/MangaDock",
                         forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = [
            "keyword": title,
            "filter": ["type": [1]],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await URLSession.shared.data(
                for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200 else { return nil }
            let decoded = try JSONDecoder().decode(
                SearchResponse.self, from: data)
            // 优先标题完全一致的条目，否则取第一个
            let subject = decoded.data.first {
                $0.name == title || $0.nameCN == title
            } ?? decoded.data.first
            guard let subject else { return Entry() }
            let summary = subject.summary?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Entry(
                cover: subject.images?.large ?? subject.images?.common,
                summary: (summary?.isEmpty == false) ? summary : nil)
        } catch {
            return nil
        }
    }
}
