import Foundation

// MARK: - 运行日志（3.18 按 XMGO 的 AppLog 重做）
//
// 旧诊断日志要先在设置里打开开关、只能全选复制，分享不方便。
// 新版照 XMGO 的做法：
// - 常开，不用开关；分 info / warn / error 三级，每条带时间与分类。
// - 内存环形缓冲 500 条 + 按天写文件（Caches/mangadock-logs/
//   log-YYYY-MM-DD.txt），只保留最近 3 天，启动时清理过期文件。
//   文件是事实来源：App 被杀后重开，日志还在。
// - 设置里的「运行日志」页可筛选仅错误、分享导出文件、清空。
//
// 隐私：不记密码与完整签名 URL。消息里的 URL 一律脱敏为
// 域名 + 路径 + 查询参数名（不带值），错误文本同样过一遍。

enum AppLog {
    enum Level: String {
        case info
        case warn
        case error
    }

    enum Category: String {
        case app
        case crash
        case net
        case listen
        case reader
        case download
        case translate
        case aidoku
        case other

        /// 旧 diag() 的字符串分类映射到新分类，未知归 other。
        static func from(_ raw: String) -> Category {
            switch raw {
            case "app", "mem": return .app
            case "crash": return .crash
            case "net", "cache": return .net
            case "listen": return .listen
            case "reader", "read", "paint", "webtoon", "prepare",
                 "timing", "decode", "series", "adopt": return .reader
            case "download": return .download
            case "translate": return .translate
            case "aidoku": return .aidoku
            default: return .other
            }
        }
    }

    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let date: Date
        let level: Level
        let category: Category
        let message: String
    }

    static let maxBufferEntries = 500
    static let retentionDays = 3
    static let maxViewerEntries = 1000

    private static let queue = DispatchQueue(label: "mangadock.applog")
    private static var buffer: [Entry] = []
    private static var didPruneThisLaunch = false

    // MARK: - Public API

    static func startUp() {
        queue.async {
            pruneOldFilesLocked()
            didPruneThisLaunch = true
        }
    }

    static func info(_ category: Category, _ message: String) {
        log(level: .info, category: category, message)
    }

    static func warn(_ category: Category, _ message: String) {
        log(level: .warn, category: category, message)
    }

    static func error(_ category: Category, _ message: String) {
        log(level: .error, category: category, message)
    }

    static func log(level: Level, category: Category, _ message: String) {
        let entry = Entry(date: Date(), level: level, category: category,
                          message: sanitized(scrubURLs(in: message)))
        queue.async {
            appendLocked(entry)
        }
    }

    /// 崩溃定位面包屑：同步写文件再返回。普通 log 走 async 队列，
    /// 进程在几毫秒内崩掉时排队中的行会丢（3.41 图源闪退就因此
    /// 看不到崩溃点）；关键阶段用这个，崩了也能从日志读到最后一步。
    /// 只在低频关键路径用，别拿它记高频日志（每次都做文件 IO）。
    static func breadcrumb(_ category: Category, _ message: String) {
        let entry = Entry(date: Date(), level: .info, category: category,
                          message: sanitized(scrubURLs(in: message)))
        queue.sync {
            appendLocked(entry)
        }
    }

    private static func appendLocked(_ entry: Entry) {
        if !didPruneThisLaunch {
            pruneOldFilesLocked()
            didPruneThisLaunch = true
        }
        buffer.append(entry)
        if buffer.count > maxBufferEntries {
            buffer.removeFirst(buffer.count - maxBufferEntries)
        }
        appendLineLocked(format(entry))
    }

    /// 最近 3 天全部条目，最新在前。读文件而非缓冲，重启后仍在。
    static func recentEntries() -> [Entry] {
        queue.sync { recentEntriesLocked() }
    }

    static func errorEntries() -> [Entry] {
        recentEntries().filter { $0.level == .error }
    }

    /// 导出文本：最近 3 天全部条目，旧到新（分享出去按时间读）。
    static func exportText() -> String {
        queue.sync {
            recentEntriesLocked().reversed().map(format).joined(separator: "\n")
        }
    }

    static func prepareExportFile() -> URL? {
        let text = exportText()
        let name = "mangadock-log-\(dayString(Date())).txt"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(name)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    static func clearAll() {
        queue.sync {
            buffer.removeAll()
            guard let dir = directory() else { return }
            guard let names = try? FileManager.default.contentsOfDirectory(
                atPath: dir.path) else { return }
            for name in names where name.hasPrefix("log-") {
                try? FileManager.default.removeItem(
                    at: dir.appendingPathComponent(name))
            }
        }
    }

    // MARK: - Redaction

    /// 域名 + 路径 + 查询参数名，值（token、签名）丢弃。
    static func redactURL(_ url: URL) -> String {
        var out = ""
        if let scheme = url.scheme { out += scheme + "://" }
        if let host = url.host { out += host }
        out += url.path
        if let query = url.query, !query.isEmpty {
            let names = query.split(separator: "&").compactMap {
                $0.split(separator: "=", maxSplits: 1).first.map(String.init)
            }
            if !names.isEmpty { out += "?" + names.joined(separator: "&") }
        }
        return out
    }

    static func scrubURLs(in text: String) -> String {
        guard text.contains("http") else { return text }
        guard let regex = try? NSRegularExpression(
            pattern: "https?://[^\\s\"'<>]+") else { return text }
        let range = NSRange(text.startIndex..., in: text)
        var result = text
        for match in regex.matches(in: text, range: range).reversed() {
            guard let matchRange = Range(match.range, in: text) else { continue }
            let raw = String(text[matchRange])
            if let url = URL(string: raw) {
                result.replaceSubrange(matchRange, with: redactURL(url))
            } else {
                result.replaceSubrange(matchRange, with: "<url>")
            }
        }
        return result
    }

    // MARK: - Internals (all run on `queue`)

    private static func directory() -> URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("mangadock-logs", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func fileURL(for date: Date) -> URL? {
        guard let dir = directory() else { return nil }
        return dir.appendingPathComponent("log-\(dayString(date)).txt")
    }

    private static func appendLineLocked(_ line: String) {
        guard let url = fileURL(for: Date()) else { return }
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                return
            }
        } else {
            try? data.write(to: url, options: [])
        }
    }

    private static func recentEntriesLocked() -> [Entry] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var all: [Entry] = []
        for back in 0..<retentionDays {
            guard let day = calendar.date(byAdding: .day, value: -back, to: today),
                  let url = fileURL(for: day),
                  let text = try? String(contentsOf: url, encoding: .utf8)
            else { continue }
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                if let entry = parse(String(line)) { all.append(entry) }
            }
        }
        all.sort { $0.date > $1.date }
        if all.count > maxViewerEntries {
            all.removeLast(all.count - maxViewerEntries)
        }
        return all
    }

    private static func pruneOldFilesLocked() {
        guard let dir = directory(),
              let names = try? FileManager.default.contentsOfDirectory(
                atPath: dir.path) else { return }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        guard let cutoff = calendar.date(
            byAdding: .day, value: -(retentionDays - 1), to: today) else { return }
        for name in names where name.hasPrefix("log-") && name.hasSuffix(".txt") {
            let dayPart = name.dropFirst("log-".count).dropLast(".txt".count)
            guard let day = dayFormatter().date(from: String(dayPart)),
                  day < cutoff else { continue }
            try? FileManager.default.removeItem(
                at: dir.appendingPathComponent(name))
        }
    }

    // MARK: - Formatting

    private static func dayString(_ date: Date) -> String {
        dayFormatter().string(from: date)
    }

    private static func dayFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    private static func lineFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }

    /// `2026-12-15 11:21:10 [info] [listen] message`
    private static func format(_ entry: Entry) -> String {
        "\(lineFormatter().string(from: entry.date)) [\(entry.level.rawValue)] [\(entry.category.rawValue)] \(entry.message)"
    }

    private static func parse(_ line: String) -> Entry? {
        guard line.count > 19 else { return nil }
        let dateText = String(line.prefix(19))
        guard let date = lineFormatter().date(from: dateText) else { return nil }
        let rest = line.dropFirst(19)
        let parts = rest.split(separator: "]", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let levelText = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: " ["))
        let categoryText = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " ["))
        guard let level = Level(rawValue: levelText),
              let category = Category(rawValue: categoryText) else { return nil }
        let message = parts[2].trimmingCharacters(in: .whitespaces)
        return Entry(date: date, level: level, category: category, message: message)
    }

    private static func sanitized(_ message: String) -> String {
        message.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}

// MARK: - Convenience (旧 diag() 调用点保持不变)

func diag(_ category: String, _ text: @autoclosure () -> String,
          level: AppLog.Level = .info) {
    AppLog.log(level: level, category: .from(category), text())
}

/// 后台上下文记日志：AppLog 内部队列线程安全，直接调即可。
func diagAsync(_ category: String, _ text: @autoclosure @escaping () -> String,
               level: AppLog.Level = .info) {
    AppLog.log(level: level, category: .from(category), text())
}

func diagElapsed(_ since: Date) -> String {
    "\(Int(Date().timeIntervalSince(since) * 1000))ms"
}

func diagBytes(_ count: Int) -> String {
    let kb = Double(count) / 1024
    if kb < 1 { return "\(count)B" }
    if kb < 1024 { return String(format: "%.0fKB", kb) }
    return String(format: "%.1fMB", kb / 1024)
}

// MARK: - Crash / memory

extension AppLog {
    /// 「这一轮 App 还活着」的标记。崩溃或被系统强杀时没人来清它，
    /// 下次启动看到它还在 = 上次是异常退出。
    static let sessionKey = "mangadock.diagnostics.sessionActive"

    static func markSessionStart() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: sessionKey) {
            error(.crash, "上次未正常退出（崩溃、被系统回收，或强杀）· mem=\(memoryFootprint())")
        }
        defaults.set(true, forKey: sessionKey)
        info(.app, "启动 · mem=\(memoryFootprint())")
    }

    /// 进后台时调：这一轮算正常收尾，把标记清掉。
    static func markSessionClean() {
        UserDefaults.standard.set(false, forKey: sessionKey)
    }

    static func memoryFootprint() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size
                                           / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return "?" }
        return String(format: "%.0fMB", Double(info.phys_footprint) / 1024 / 1024)
    }
}
