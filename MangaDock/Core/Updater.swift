import CryptoKit
import Foundation
import SwiftUI

/// 应用内更新（iOS），数据源是 GitHub Release。
///
/// iOS 没有静默安装的口子，所以这里只做到「查版本 → 把 IPA 抓到本机 →
/// 拉起分享面板」，签名安装交给 LcSign / SideStore / AltStore。
///
/// 3.6 之前查的是 WebDAV 上的一份清单（要手动往 NAS 放 latest-ios.json），
/// 现在直接查 GitHub：CI 每次发版都把 CHANGELOG 写进 Release 说明，
/// 更新页能顺带显示「这版改了什么」，也不用再维护第二份清单。
///
/// GitHub API 未授权配额是 60 次/小时/IP。自动检查 6 小时节流一次，
/// 正常用碰不到上限；万一配额被共享出口占满（403/429），改走
/// `github.com/.../releases/latest` 的重定向兜底查版本（不走 API，
/// 不受配额影响），代价是拿不到更新说明和包大小。
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    private static let repo = "kar-liang/MangaDock"
    private static let lastAutoCheckKey = "mangadock.update.lastAutoCheck"
    private static let autoCheckInterval: TimeInterval = 6 * 3600

    enum Phase: Equatable {
        case idle
        case checking
        /// 已经是最新
        case latest(version: String)
        case found(UpdateInfo)
        /// 0…1，未知总量时给 -1
        case downloading(progress: Double)
        /// IPA 已落到沙盒，带上本地路径
        case ready(path: String)
        case failed(String)
    }

    struct UpdateInfo: Equatable {
        var versionName: String
        var downloadURL: String
        var size: Int64?
        var sha256: String?
        var notes: String
        var publishedAt: Date?
        var htmlURL: String
    }

    @Published private(set) var phase: Phase = .idle
    /// 上次检查完成的时间，界面上显示「上次检查：3 分钟前」
    @Published private(set) var lastChecked: Date?
    /// 查到的新版本号（设置页行上标「有新版」用），没查到/已最新时为 nil
    @Published private(set) var availableVersion: String?

    var hasUpdate: Bool { availableVersion != nil }

    private var downloadTask: URLSessionDownloadTask?
    private var downloadDelegate: DownloadDelegate?
    private var downloadCancelled = false

    // MARK: - 版本

    static var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
    }

    static var currentText: String { "\(currentVersion) (\(currentBuild))" }

    /// "v3.10" → [3, 10]；带后缀的（3.6-beta）只取核心段。
    nonisolated static func versionSegments(_ version: String) -> [Int] {
        var text = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        let core = text.split(separator: "-").first.map(String.init) ?? text
        return core.split(separator: ".").map { Int($0.filter(\.isNumber)) ?? 0 }
    }

    /// 按段比较：3.10 > 3.9，3.5.1 > 3.5，相等不算新。
    nonisolated static func isNewerVersion(_ remote: String, than current: String) -> Bool {
        let r = versionSegments(remote)
        let c = versionSegments(current)
        for i in 0..<max(r.count, c.count) {
            let rv = i < r.count ? r[i] : 0
            let cv = i < c.count ? c[i] : 0
            if rv != cv { return rv > cv }
        }
        return false
    }

    // MARK: - 检查

    /// 启动时静默检查：6 小时内查过就跳过，失败不打扰（不进 failed 状态）。
    func checkSilentlyIfStale() async {
        if let last = UserDefaults.standard.object(forKey: Self.lastAutoCheckKey) as? Date,
           Date().timeIntervalSince(last) < Self.autoCheckInterval {
            return
        }
        UserDefaults.standard.set(Date(), forKey: Self.lastAutoCheckKey)
        await check(manual: false)
    }

    func check(manual: Bool) async {
        if case .downloading = phase { return }
        if case .checking = phase { return }
        phase = .checking
        do {
            let info = try await fetchLatest()
            lastChecked = Date()
            if Self.isNewerVersion(info.versionName, than: Self.currentVersion) {
                availableVersion = info.versionName
                phase = .found(info)
            } else {
                availableVersion = nil
                phase = .latest(version: info.versionName)
            }
        } catch {
            if manual {
                phase = .failed(Self.friendly(error))
            } else {
                // 自动检查失败就当没查过，界面上不留痕迹
                phase = .idle
            }
        }
    }

    private enum FetchError: Error {
        case http(Int)
        case badPayload
    }

    private func fetchLatest() async throws -> UpdateInfo {
        do {
            return try await fetchFromAPI()
        } catch FetchError.http(let code) where code == 403 || code == 429 {
            // API 配额耗尽：走网页重定向兜底，不占 API 配额
            return try await fetchFromRedirect()
        }
    }

    private func fetchFromAPI() async throws -> UpdateInfo {
        let url = URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("MangaDock/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw FetchError.badPayload }
        guard http.statusCode == 200 else { throw FetchError.http(http.statusCode) }
        guard let info = Self.parseRelease(data) else { throw FetchError.badPayload }
        return info
    }

    /// `releases/latest` 会 302 到 `releases/tag/vX.Y`，跟随重定向后
    /// 从最终 URL 里读 tag。拿不到说明和大小，下载地址按固定规则拼。
    private func fetchFromRedirect() async throws -> UpdateInfo {
        let url = URL(string: "https://github.com/\(Self.repo)/releases/latest")!
        var request = URLRequest(url: url)
        request.setValue("MangaDock/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let finalURL = response.url,
              let tag = Self.tagFromRedirectURL(finalURL) else {
            throw FetchError.badPayload
        }
        return UpdateInfo(
            versionName: tag,
            downloadURL: "https://github.com/\(Self.repo)/releases/download/\(tag)/MangaDock.ipa",
            size: nil,
            sha256: nil,
            notes: "",
            publishedAt: nil,
            htmlURL: finalURL.absoluteString)
    }

    nonisolated static func tagFromRedirectURL(_ url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        guard let tagIndex = parts.firstIndex(of: "tag"), tagIndex + 1 < parts.count else {
            return nil
        }
        let tag = parts[tagIndex + 1]
        return tag.isEmpty ? nil : tag
    }

    nonisolated static func parseRelease(_ data: Data) -> UpdateInfo? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = (object["tag_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tag.isEmpty else {
            return nil
        }

        let assets = object["assets"] as? [[String: Any]] ?? []
        let ipa = assets.first { ($0["name"] as? String) == "MangaDock.ipa" }
            ?? assets.first { (($0["name"] as? String) ?? "").lowercased().hasSuffix(".ipa") }
        guard let ipa,
              let downloadURL = ipa["browser_download_url"] as? String,
              !downloadURL.isEmpty else {
            return nil
        }

        let size = (ipa["size"] as? Int64) ?? Int64(ipa["size"] as? Int ?? 0)
        var sha: String?
        if let digest = ipa["digest"] as? String, digest.hasPrefix("sha256:") {
            sha = String(digest.dropFirst("sha256:".count)).lowercased()
        }

        // Release 说明尾部是 CI 拼的安装提示，更新页里只展示正文部分
        var notes = (object["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let cut = notes.range(of: "\n---") {
            notes = String(notes[..<cut.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var publishedAt: Date?
        if let stamp = object["published_at"] as? String {
            publishedAt = ISO8601DateFormatter().date(from: stamp)
        }

        return UpdateInfo(
            versionName: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
            downloadURL: downloadURL,
            size: size > 0 ? size : nil,
            sha256: sha,
            notes: notes,
            publishedAt: publishedAt,
            htmlURL: object["html_url"] as? String
                ?? "https://github.com/\(repo)/releases/tag/\(tag)")
    }

    private static func friendly(_ error: Error) -> String {
        if let fetch = error as? FetchError {
            switch fetch {
            case .http(let code):
                return "GitHub 返回了 \(code)，稍后再试。"
            case .badPayload:
                return "没读懂 GitHub 的返回，稍后再试。"
            }
        }
        return (error as NSError).localizedDescription
    }

    // MARK: - 下载

    func download() async {
        guard case .found(let info) = phase else { return }
        guard let url = URL(string: info.downloadURL) else {
            phase = .failed("下载地址不对：\(info.downloadURL)")
            return
        }

        let dir = Self.updateDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileName = url.lastPathComponent.isEmpty ? "MangaDock.ipa" : url.lastPathComponent
        let target = dir.appendingPathComponent(fileName)

        downloadCancelled = false
        phase = .downloading(progress: 0)

        let delegate = DownloadDelegate()
        downloadDelegate = delegate
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: url)
        downloadTask = task

        let result: Result<URL, Error> = await withCheckedContinuation { continuation in
            delegate.onProgress = { [weak self] value in
                Task { @MainActor [weak self] in
                    guard let self, case .downloading = self.phase else { return }
                    self.phase = .downloading(progress: value)
                }
            }
            delegate.onFinish = { result in
                continuation.resume(returning: result)
            }
            task.resume()
        }
        downloadTask = nil
        downloadDelegate = nil
        session.finishTasksAndInvalidate()

        switch result {
        case .failure(let error):
            if downloadCancelled {
                phase = .found(info)
            } else {
                phase = .failed("下载失败：\((error as NSError).localizedDescription)")
            }
            return
        case .success(let temp):
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.moveItem(at: temp, to: target)
            } catch {
                phase = .failed("文件保存失败：\((error as NSError).localizedDescription)")
                return
            }
        }

        // 大小对不上多半是下到一半的残包，别递给自签工具
        if let expected = info.size,
           let actual = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.size] as? Int64,
           actual != expected {
            try? FileManager.default.removeItem(at: target)
            phase = .failed("下载不完整（大小对不上），文件已删掉，重下一遍。")
            return
        }

        if let expected = info.sha256 {
            let actual = Self.sha256(of: target)
            if actual != expected.lowercased() {
                try? FileManager.default.removeItem(at: target)
                phase = .failed("校验没通过（sha256 对不上），文件已删掉，重下一遍。")
                return
            }
        }

        phase = .ready(path: target.path)
    }

    func cancelDownload() {
        downloadCancelled = true
        downloadTask?.cancel()
    }

    /// IPA 落在 App 的 Documents 里 —— Info.plist 开了 UIFileSharingEnabled，
    /// 所以「文件」App 的「我的 iPhone → 漫画坞」里直接能看到，也能再分享出去。
    static var updateDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("updates", isDirectory: true)
    }

    static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 1 << 20)) ?? nil
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// URLSessionDownloadDelegate 的回调不在主线程上，进度和结果都经闭包回主 actor。
/// `didFinishDownloadingTo` 里的临时文件必须在回调返回前搬走。
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    var onProgress: (Double) -> Void = { _ in }
    var onFinish: (Result<URL, Error>) -> Void = { _ in }
    private var finished = false

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        onFinish(result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let progress = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : -1
        onProgress(progress)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // 404 之类也会走到这里（下到的是错误页），先看状态码
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            finish(.failure(NSError(domain: "MangaDock.Update", code: http.statusCode,
                                    userInfo: [NSLocalizedDescriptionKey: "服务器返回 \(http.statusCode)"])))
            return
        }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("mangadock-update-\(UUID().uuidString).ipa")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            finish(.success(dest))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        }
    }
}
