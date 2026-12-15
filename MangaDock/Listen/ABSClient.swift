import Foundation

/// Audiobookshelf 客户端。接口全部按 2.37.1 本地探针实测写：
/// 登录只有 POST /login（没有 /api/login）；播流与封面 URL 拼 ?token=；
/// 进度 15 秒心跳 sync、暂停 PATCH 兜底；session 关闭即删转码文件。
///
/// 认证恢复顺序（防封关键）：401 → 先 refresh 轮换 → 再用存的密码重登 →
/// 还失败就抛 authFailed 让上层熔断，不连环重试撞服务器的失败计数。
final class ABSClient {
    let base: URL

    var accessToken: String?
    var legacyToken: String?
    var refreshToken: String?

    /// token 变化时回调（上层存钥匙串）
    var onTokensChanged: (() -> Void)?
    /// 用保存的密码重登。成功时应更新本实例的 token 并返回 true。
    var relogin: (() async -> Bool)?

    private let session: URLSession

    init(base: URL) {
        // 去掉末尾斜杠，拼路径时统一
        var text = base.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        self.base = URL(string: text) ?? base
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    enum ABSError: LocalizedError, Equatable {
        case authFailed
        case http(Int)
        /// 解析失败时带上出错字段路径，界面上能直接看出是哪个字段对不上
        case badResponse(String)
        case sessionExpired

        var errorDescription: String? {
            switch self {
            case .authFailed: return "账号或密码不对（401）"
            case .http(let code): return "服务器返回 \(code)"
            case .badResponse(let detail):
                return detail.isEmpty ? "服务器返回了看不懂的内容"
                    : "服务器返回了看不懂的内容（\(detail)）"
            case .sessionExpired: return "播放会话已失效"
            }
        }
    }

    /// 把 DecodingError 压成一句可读的字段路径，如 media.metadata.narrators
    static func decodeDetail(_ error: Error) -> String {
        guard let decodingError = error as? DecodingError else { return "" }
        let context: DecodingError.Context
        switch decodingError {
        case .typeMismatch(_, let ctx), .valueNotFound(_, let ctx),
             .keyNotFound(_, let ctx), .dataCorrupted(let ctx):
            context = ctx
        @unknown default:
            return ""
        }
        let path = context.codingPath.map { key in
            key.intValue.map { "[\($0)]" } ?? key.stringValue
        }.joined(separator: ".")
        return path.isEmpty ? context.debugDescription : path
    }

    // MARK: - 认证恢复的纯逻辑（抽出来给测试钉死顺序）

    enum AuthRecovery: Equatable {
        case refresh
        case relogin
        case giveUp
    }

    /// 第 n 次拿到 401 时该怎么办：先刷新 token，再重登，再不行熔断。
    static func recovery(afterUnauthorizedCount count: Int) -> AuthRecovery {
        switch count {
        case 1: return .refresh
        case 2: return .relogin
        default: return .giveUp
        }
    }

    // MARK: - 基础请求

    private func url(_ path: String) -> URL {
        URL(string: base.absoluteString + path)!
    }

    private func makeRequest(_ path: String, method: String = "GET",
                             token: String?) -> URLRequest {
        var request = URLRequest(url: url(path))
        request.httpMethod = method
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.7"
        request.setValue("MangaDock/\(version)", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ABSError.badResponse("") }
        return (data, http)
    }

    /// 带认证的请求：401 时按 recovery 顺序恢复后重试，最多三轮。
    private func authed<T>(_ perform: (String) async throws -> T) async throws -> T {
        var unauthorizedCount = 0
        while true {
            do {
                return try await perform(accessToken ?? legacyToken ?? "")
            } catch ABSError.http(401) {
                unauthorizedCount += 1
                switch Self.recovery(afterUnauthorizedCount: unauthorizedCount) {
                case .refresh:
                    guard (try? await refreshTokens()) != nil else {
                        // 刷新失败直接进重登那一轮
                        unauthorizedCount += 1
                        guard let relogin, await relogin() else { throw ABSError.authFailed }
                        continue
                    }
                case .relogin:
                    guard let relogin, await relogin() else { throw ABSError.authFailed }
                case .giveUp:
                    throw ABSError.authFailed
                }
            }
        }
    }

    private func getJSON<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
        try await authed { token in
            let (data, http) = try await send(makeRequest(path, token: token))
            guard http.statusCode == 200 else { throw ABSError.http(http.statusCode) }
            do {
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                throw ABSError.badResponse(Self.decodeDetail(error))
            }
        }
    }

    private func postJSON<T: Decodable>(_ path: String, body: [String: Any],
                                        as type: T.Type) async throws -> T {
        try await authed { token in
            var request = makeRequest(path, method: "POST", token: token)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, http) = try await send(request)
            guard (200..<300).contains(http.statusCode) else { throw ABSError.http(http.statusCode) }
            do {
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                throw ABSError.badResponse(Self.decodeDetail(error))
            }
        }
    }

    /// 无返回体的写操作。404 在 sync/close 语境下是 session 失效，单独抛。
    private func write(_ path: String, method: String, body: [String: Any]?,
                       notFoundIsSessionExpired: Bool = false) async throws {
        try await authed { token in
            var request = makeRequest(path, method: method, token: token)
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (_, http) = try await send(request)
            if http.statusCode == 404, notFoundIsSessionExpired {
                throw ABSError.sessionExpired
            }
            guard (200..<300).contains(http.statusCode) else { throw ABSError.http(http.statusCode) }
        }
    }

    // MARK: - 登录与状态

    /// 连通性检查（添加页用）：不需要认证，能确认「是 ABS + 版本」。
    static func checkServer(base: URL) async throws -> ABSStatusResponse {
        var text = base.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text + "/status") else { throw ABSError.badResponse("") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ABSError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        do {
            return try JSONDecoder().decode(ABSStatusResponse.self, from: data)
        } catch {
            throw ABSError.badResponse("")
        }
    }

    func login(username: String, password: String) async throws -> ABSUser {
        var request = makeRequest("/login", method: "POST", token: nil)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 不带这个头 refreshToken 只以 cookie 下发，Swift 拿不到
        request.setValue("true", forHTTPHeaderField: "x-return-tokens")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["username": username, "password": password])
        let (data, http) = try await send(request)
        guard http.statusCode == 200 else {
            throw http.statusCode == 401 ? ABSError.authFailed : ABSError.http(http.statusCode)
        }
        do {
            let user = try JSONDecoder().decode(ABSLoginResponse.self, from: data).user
            adopt(user)
            return user
        } catch {
            throw ABSError.badResponse("")
        }
    }

    func refreshTokens() async throws {
        guard let refreshToken, !refreshToken.isEmpty else { throw ABSError.authFailed }
        var request = makeRequest("/auth/refresh", method: "POST", token: nil)
        request.setValue(refreshToken, forHTTPHeaderField: "x-refresh-token")
        let (data, http) = try await send(request)
        guard http.statusCode == 200 else { throw ABSError.authFailed }
        do {
            let user = try JSONDecoder().decode(ABSRefreshResponse.self, from: data).user
            adopt(user)
        } catch {
            throw ABSError.badResponse("")
        }
    }

    private func adopt(_ user: ABSUser) {
        if let token = user.accessToken { accessToken = token }
        if let token = user.token { legacyToken = token }
        if let token = user.refreshToken { refreshToken = token }
        onTokensChanged?()
    }

    /// 轻量凭据验证（状态探测用）：GET /api/me，200 即凭据有效。
    func verifyCredentials() async throws {
        _ = try await me()
    }

    func me() async throws -> ABSUser {
        try await getJSON("/api/me", as: ABSUser.self)
    }

    // MARK: - 书库与书

    func libraries() async throws -> [ABSLibrary] {
        try await getJSON("/api/libraries", as: ABSLibrariesResponse.self).libraries
    }

    func items(libraryId: String, page: Int, limit: Int = 50) async throws -> (items: [ABSBookListItem], total: Int) {
        let path = "/api/libraries/\(libraryId)/items?limit=\(limit)&page=\(page)&sort=media.metadata.title&desc=0"
        let response = try await getJSON(path, as: ABSItemsResponse.self)
        return (response.results, response.total)
    }

    func search(libraryId: String, query: String) async throws -> [ABSBookDetail] {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let response = try await getJSON("/api/libraries/\(libraryId)/search?q=\(encoded)",
                                         as: ABSSearchResponse.self)
        return response.book.map(\.libraryItem)
    }

    func item(id: String) async throws -> ABSBookDetail {
        try await getJSON("/api/items/\(id)", as: ABSBookDetail.self)
    }

    /// 下载书文件夹里的某个文件（字幕等附属文件），按 ino 取
    func fileData(itemId: String, ino: String) async throws -> Data {
        try await authed { token in
            let (data, http) = try await send(
                makeRequest("/api/items/\(itemId)/file/\(ino)", token: token))
            guard http.statusCode == 200 else { throw ABSError.http(http.statusCode) }
            return data
        }
    }

    func itemsInProgress(limit: Int = 25) async throws -> [ABSBookListItem] {
        try await getJSON("/api/me/items-in-progress?limit=\(limit)",
                          as: ABSItemsInProgressResponse.self).libraryItems
    }

    // MARK: - 播放与进度

    /// iOS 能直链播的格式。声明全了服务器才不会动不动转码。
    static let supportedMimeTypes = [
        "audio/mpeg", "audio/mp4", "audio/x-m4a", "audio/aac",
        "audio/flac", "audio/ogg", "audio/wav", "audio/x-wav",
    ]

    func play(itemId: String, deviceId: String, forceTranscode: Bool = false) async throws -> ABSPlaySession {
        try await postJSON("/api/items/\(itemId)/play", body: [
            "deviceInfo": [
                "deviceId": deviceId,
                "clientName": "MangaDock",
                "clientVersion": Updater.currentVersion,
            ],
            "forceDirectPlay": false,
            "forceTranscode": forceTranscode,
            "supportedMimeTypes": Self.supportedMimeTypes,
            "mediaPlayer": "AVPlayer",
        ], as: ABSPlaySession.self)
    }

    /// 流 URL 里 token 的形态（只报种类和长度，日志脱敏用，绝不记值）
    /// 播流请求头：HLS 播放列表 URL 上的 ?token= 不会带到分片请求，
    /// 分片会因无鉴权被拒（转码播不出来）；用 Authorization 头给
    /// 播放器的每个请求（播放列表 + 分片）都带上。与 streamURL
    /// 同一 token 口径：legacy 优先。
    var streamingAuthorizationHeader: String? {
        if let legacyToken { return "Bearer \(legacyToken)" }
        if let accessToken { return "Bearer \(accessToken)" }
        return nil
    }

    var streamTokenDescription: String {
        if let legacyToken { return "legacy(\(legacyToken.count))" }
        if let accessToken { return "jwt(\(accessToken.count))" }
        return "无"
    }

    /// 15 秒心跳。session 被顶掉/服务器重启后 sync 返回 404 →
    /// 抛 sessionExpired，上层静默改走 PATCH，不要重试。
    func sync(sessionId: String, currentTime: Double, timeListened: Double,
              duration: Double) async throws {
        try await write("/api/session/\(sessionId)/sync", method: "POST", body: [
            "currentTime": currentTime,
            "timeListened": timeListened,
            "duration": duration,
        ], notFoundIsSessionExpired: true)
    }

    func closeSession(sessionId: String, currentTime: Double, timeListened: Double,
                      duration: Double) async throws {
        try await write("/api/session/\(sessionId)/close", method: "POST", body: [
            "currentTime": currentTime,
            "timeListened": timeListened,
            "duration": duration,
        ], notFoundIsSessionExpired: true)
    }

    /// 无进度记录时服务器返回 404 → 当作 nil，不是错误。
    func progress(itemId: String) async throws -> ABSProgress? {
        do {
            return try await getJSON("/api/me/progress/\(itemId)", as: ABSProgress.self)
        } catch ABSError.http(404) {
            return nil
        }
    }

    func patchProgress(itemId: String, currentTime: Double, duration: Double,
                       isFinished: Bool? = nil) async throws {
        var body: [String: Any] = [
            "currentTime": currentTime,
            "duration": duration,
            "progress": duration > 0 ? min(1, max(0, currentTime / duration)) : 0,
        ]
        if let isFinished { body["isFinished"] = isFinished }
        try await write("/api/me/progress/\(itemId)", method: "PATCH", body: body)
    }

    func markFinished(itemId: String, duration: Double) async throws {
        try await patchProgress(itemId: itemId, currentTime: duration,
                                duration: duration, isFinished: true)
    }

    // MARK: - URL 拼装（播流/封面必须 ?token=，AVPlayer 加不了头）

    private var streamToken: String { legacyToken ?? accessToken ?? "" }

    func coverURL(itemId: String) -> URL? {
        URL(string: base.absoluteString + "/api/items/\(itemId)/cover?token=\(streamToken)")
    }

    /// 把一条直链流的文件下载到本地（章节缓存用）。URL 自带 ?token=，
    /// 下载任务直接用；校验 200 且非空才落盘，失败抛错不留半成品。
    func downloadStream(url: URL, to destination: URL) async throws -> Int64 {
        let (tempURL, response) = try await URLSession.shared.download(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ABSError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: tempURL, to: destination)
        let size = (try? fm.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?
            .int64Value ?? 0
        guard size > 0 else {
            try? fm.removeItem(at: destination)
            throw ABSError.badResponse("缓存文件为空")
        }
        return size
    }

    func streamURL(contentUrl: String) -> URL? {
        let separator = contentUrl.contains("?") ? "&" : "?"
        return URL(string: base.absoluteString + contentUrl + separator + "token=\(streamToken)")
    }
}
