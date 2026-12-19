import Foundation
import Observation

/// 听书播放设置：从 XMGO 的 PlaybackSettingsStore 瘦身移植。
/// 保留倍速（按书记忆，XMGO 是按专辑）、定时关闭、预加载开关；
/// 砍掉片头片尾跳过、音质档位、跳过推荐——ABS 章节已分好段，
/// 跳片头反而会切掉正文，音质由服务器直链/转码决定。

struct ListenPlaybackSettings: Codable, Equatable {
    /// 默认倍速；调过倍速的书用自己的值（见 store 的 bookSpeeds）。
    var speed: Double = 1

    static let speedRange: ClosedRange<Double> = 0.5...3

    func clamped() -> ListenPlaybackSettings {
        var copy = self
        copy.speed = speed.isFinite
            ? min(max(speed, Self.speedRange.lowerBound), Self.speedRange.upperBound)
            : 1
        return copy
    }
}

enum ListenSleepMode: String, Codable, CaseIterable {
    case afterDuration
    case endOfChapter

    var label: String {
        switch self {
        case .afterDuration: return "倒计时"
        case .endOfChapter: return "听完本章"
        }
    }
}

struct ListenSleepRequest: Codable, Equatable {
    var mode: ListenSleepMode = .afterDuration
    var minutes: Int = 30
    /// 倒计时模式：到点后等本章播完再停，而不是立刻停
    var waitForEnd: Bool = false

    static let minutesRange: ClosedRange<Int> = 1...1440

    func clamped() -> ListenSleepRequest {
        var copy = self
        copy.minutes = min(max(minutes, Self.minutesRange.lowerBound),
                           Self.minutesRange.upperBound)
        return copy
    }
}

/// 定时关闭的运行时判定（XMGO PlaybackPolicy 的 sleep 部分原样带）：
/// 倒计时到点、听完本章、到点等章末，三种形态。
final class ListenSleepPolicy {
    private(set) var request: ListenSleepRequest?
    private(set) var deadline: Date?
    private(set) var waitingForEnd = false

    func arm(_ request: ListenSleepRequest) {
        self.request = request
        waitingForEnd = false
        deadline = request.mode == .afterDuration
            ? Date().addingTimeInterval(TimeInterval(request.minutes * 60))
            : nil
    }

    func cancel() {
        request = nil
        deadline = nil
        waitingForEnd = false
    }

    var remaining: TimeInterval? {
        guard let deadline else { return nil }
        return max(0, deadline.timeIntervalSinceNow)
    }

    private func consume() -> Bool {
        guard request != nil else { return false }
        cancel()
        return true
    }

    /// 倒计时到点且不等章末时返回 true（只返回一次）。
    func poll() -> Bool {
        guard let request, request.mode == .afterDuration,
              let deadline, Date() >= deadline else { return false }
        if request.waitForEnd {
            waitingForEnd = true
            return false
        }
        return consume()
    }

    /// 一章播完时调用：听完本章模式、或倒计时已到点（等章末）时返回 true。
    func onChapterEnd() -> Bool {
        guard let request else { return false }
        if request.mode == .endOfChapter { return consume() }
        if waitingForEnd || (deadline.map { Date() >= $0 } ?? false) {
            return consume()
        }
        return false
    }
}

@MainActor
@Observable
final class ListenPlaybackSettingsStore {
    private(set) var global: ListenPlaybackSettings = ListenPlaybackSettings()
    /// 按书的倍速记忆：bookId → speed
    private(set) var bookSpeeds: [String: Double] = [:]
    private(set) var sleepPreset: ListenSleepRequest = ListenSleepRequest()
    private(set) var preloadNext: Bool = true

    @ObservationIgnored private let defaults: UserDefaults

    private static let globalKey = "mangadock.listen.settings.v1"
    private static let bookSpeedKey = "mangadock.listen.bookSpeeds.v1"
    private static let sleepKey = "mangadock.listen.sleepPreset.v1"
    private static let preloadKey = "mangadock.listen.preloadNext.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loadValues()
    }

    /// 备份恢复后重读全部听书设置
    func reload() {
        loadValues()
    }

    private func loadValues() {
        let decoder = JSONDecoder()
        if let data = defaults.data(forKey: Self.globalKey),
           let value = try? decoder.decode(ListenPlaybackSettings.self, from: data) {
            global = value.clamped()
        } else {
            global = ListenPlaybackSettings()
        }
        if let data = defaults.data(forKey: Self.bookSpeedKey),
           let value = try? decoder.decode([String: Double].self, from: data) {
            bookSpeeds = value
        } else {
            bookSpeeds = [:]
        }
        if let data = defaults.data(forKey: Self.sleepKey),
           let value = try? decoder.decode(ListenSleepRequest.self, from: data) {
            sleepPreset = value.clamped()
        } else {
            sleepPreset = ListenSleepRequest()
        }
        preloadNext = defaults.object(forKey: Self.preloadKey) as? Bool ?? true
    }

    func speed(forBook bookId: String?) -> Double {
        guard let bookId, !bookId.isEmpty, let value = bookSpeeds[bookId] else {
            return global.speed
        }
        return value
    }

    func hasBookSpeed(_ bookId: String?) -> Bool {
        guard let bookId, !bookId.isEmpty else { return false }
        return bookSpeeds[bookId] != nil
    }

    /// 播放页里改倍速只记当前这本书；没有书上下文时改全局默认。
    func setSpeed(_ value: Double, forBook bookId: String?) {
        let clamped = min(max(value.isFinite ? value : 1,
                              ListenPlaybackSettings.speedRange.lowerBound),
                          ListenPlaybackSettings.speedRange.upperBound)
        guard let bookId, !bookId.isEmpty else {
            global.speed = clamped
            persist(global, key: Self.globalKey)
            return
        }
        bookSpeeds[bookId] = clamped
        persist(bookSpeeds, key: Self.bookSpeedKey)
    }

    func setSleepPreset(_ request: ListenSleepRequest) {
        sleepPreset = request.clamped()
        persist(sleepPreset, key: Self.sleepKey)
    }

    func setPreloadNext(_ value: Bool) {
        preloadNext = value
        defaults.set(value, forKey: Self.preloadKey)
    }

    private func persist<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }
}
