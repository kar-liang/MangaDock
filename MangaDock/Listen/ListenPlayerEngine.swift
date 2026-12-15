import AVFoundation
import Foundation
import KSPlayer
import Observation
import UIKit

/// 有声书播放引擎：XMGO 的 PlayerEngine 移植改造，播放核心换成
/// KSPlayer 的 FFmpeg 引擎（KSMEPlayer）。换引擎的原因：AVPlayer
/// 对 MP3 的 seek 靠 Xing 索引估算字节位置，远程和本地文件都偏
/// （连续播放准、拖进度偏，2026-12-15 真机确认；转码与本地缓存
/// 两条路都试过不满意），FFmpeg 扫帧头定位、seek 精确到帧。
/// 保留真机验过的部分：音频会话激活/让出时机、音量条修复、
/// 打断与路由变化处理、epoch 竞态防护、定时关闭、章节偏移模式
/// （多文件书切章 = 换流，单文件书切章 = 同一条流内 seek）；
/// 进度真相在服务器，本地只存冷启动恢复用的快照。

enum ListenPlayerState: Equatable {
    case idle, loading, playing, paused, ended, failed
}

/// 播放失败的诊断纯逻辑（抽出来给测试钉死）：日志脱敏 + 404 识别。
/// 背景（2026-12-14 真机）：直链流被服务器/代理回 404 时 AVPlayer 只给
/// 一句英文「The requested URL was not found」，没有状态码和地址形态
/// 根本分不清是文件本体读不到还是代理拦路径。
enum ListenFailureDiagnostics {
    /// URL 脱敏：scheme://host[:port]/path，查询参数只留名字，
    /// token 只报长度。路径里的 UUID/ino 是定位问题必需的，保留。
    static func sanitized(_ url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "(无法解析的 URL)"
        }
        var text = "\(components.scheme ?? "?")://\(components.host ?? "?")"
        if let port = components.port { text += ":\(port)" }
        text += components.path
        let params = (components.queryItems ?? []).map { item in
            item.name == "token" ? "token=<\(item.value?.count ?? 0)>" : item.name
        }
        if !params.isEmpty { text += "?" + params.joined(separator: "&") }
        return text
    }

    /// 是不是「地址不存在」类失败（直链 404 时值得转码重试一次）
    static func isNotFound(statusCode: Int?, errorDomain: String, errorCode: Int,
                           description: String) -> Bool {
        if statusCode == 404 { return true }
        if errorDomain == NSURLErrorDomain, errorCode == NSURLErrorFileDoesNotExist { return true }
        return description.lowercased().contains("not found")
    }

    /// 给用户看的中文失败文案（细节进日志，不把 AVFoundation 英文原样抛出去）
    static func userMessage(notFound: Bool, transcoded: Bool) -> String {
        if notFound {
            return transcoded
                ? "服务器找不到这本书的音频文件（404），转码也失败。请先在 ABS 网页端确认这本书能播；网页端也不能播，多半是服务器文件挂载或权限问题"
                : "音频地址失效（404），请重试"
        }
        return "载入音频失败，请重试"
    }
}

/// 冷启动恢复快照（本地只为迷你条/播放页先有内容，进度以服务器为准）。
struct ListenSnapshot: Codable {
    var accountId: String
    var bookId: String
    var bookTitle: String
    var author: String
    var coverURLString: String?
    var chapters: [ListenChapter]
    var chapterIndex: Int
    var position: Double
    var totalDuration: Double
}

@MainActor
@Observable
final class ListenPlayerEngine {
    static let shared = ListenPlayerEngine(
        settings: ListenPlaybackSettingsStore(),
        accountStore: .shared)

    // MARK: 可观察状态（播放页/迷你条/锁屏读这些）

    private(set) var state: ListenPlayerState = .idle
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    /// 整本时间轴上的位置（秒）
    private(set) var position: TimeInterval = 0
    /// 整本总时长（秒）
    private(set) var duration: TimeInterval = 0
    private(set) var effectiveSpeed: Double = 1
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?
    private(set) var sleepRequest: ListenSleepRequest?
    private(set) var sleepWaitingForEnd = false
    private(set) var sleepRemaining: TimeInterval?

    /// 显式 seek 计数（拖进度/点行/切章都算）：字幕视图靠它确定性
    /// 恢复跟随并定位，不再只靠位置跳变猜测（3.25 真机：拖进度
    /// 音频跳了、字幕没跳，跳变检测没兜住）
    private(set) var seekSerial = 0
    /// seek 落地计数：落地后再补一次字幕定位（远距离跳转时
    /// 懒加载行高未测准，第一次滚动可能落偏）
    private(set) var seekLandedSerial = 0

    private(set) var bookId: String?
    private(set) var bookTitle = ""
    private(set) var author = ""
    private(set) var coverURL: URL?
    private(set) var chapters: [ListenChapter] = []
    private(set) var chapterIndex = 0
    private(set) var isTranscoded = false

    var currentChapter: ListenChapter? {
        chapters.indices.contains(chapterIndex) ? chapters[chapterIndex] : nil
    }
    var currentAccountId: String? { accountId }
    var hasBook: Bool { bookId != nil }
    var chapterPosition: TimeInterval {
        guard let chapter = currentChapter else { return 0 }
        return max(0, position - chapter.start)
    }
    var chapterDuration: TimeInterval { currentChapter?.duration ?? 0 }
    /// 当前章所在的音频流下标与该流在整本时间轴上的起点（字幕匹配/换算用）
    var currentTrackIndex: Int { currentChapter?.trackIndex ?? 0 }
    var currentTrackStartOffset: Double {
        streams.indices.contains(currentTrackIndex)
            ? streams[currentTrackIndex].startOffset : 0
    }
    var trackCount: Int { streams.count }
    var canNextChapter: Bool { chapterIndex + 1 < chapters.count }
    var canPreviousChapter: Bool { chapterIndex > 0 || chapterPosition > 3 }

    // MARK: 依赖与内部状态

    @ObservationIgnored let settings: ListenPlaybackSettingsStore
    @ObservationIgnored private let accountStore: ABSAccountStore
    @ObservationIgnored private let sink = ABSProgressSink()
    @ObservationIgnored private let sleepPolicy = ListenSleepPolicy()
    @ObservationIgnored private let nowPlaying = ListenNowPlayingController()
    /// 当前流的 FFmpeg 播放器（换流时重建，旧的 shutdown）
    @ObservationIgnored private var player: KSMEPlayer?
    /// 预加载好的下一条流播放器（章末切换直接接管，不等打开）
    @ObservationIgnored private var prefetchedPlayer: (streamIndex: Int, player: KSMEPlayer)?
    @ObservationIgnored private let defaults: UserDefaults

    @ObservationIgnored private var client: ABSClient?
    @ObservationIgnored private var accountId: String?
    @ObservationIgnored private var streams: [ListenTrackStream] = []
    @ObservationIgnored private var loadedStreamIndex: Int?
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var wantsPlayback = false
    /// 播放器就绪后要落到的流内时间（就绪前 seek 先记下）
    @ObservationIgnored private var pendingItemTime: Double?
    /// 最近一次缓冲进度（0-100，诊断日志用）
    @ObservationIgnored private var lastBufferingProgress = 0
    @ObservationIgnored private var interrupted = false
    @ObservationIgnored private var sessionActive = false
    @ObservationIgnored private var needsLoad = false
    /// needsLoad 暂停态下用户点选/拖动的落点：会话还没建、不能立刻 seek，
    /// 先记下，下次 play() 重建会话时按 explicitStart 原样用，
    /// 不走断点恢复的取大口径（否则点比断点靠前的行会被顶回断点）
    @ObservationIgnored private var pendingExplicitStart: Double?
    /// 起播诊断计时（item 未就绪期间）
    @ObservationIgnored private var bufferingDiagSince: Date?
    @ObservationIgnored private var lastBufferingDiag: Date?
    /// 卡住诊断的墙钟定时器：周期时间观察者只在播放推进时才触发，
    /// 起播前卡住（item 未就绪、播放器没在播）时 tick 不跑，
    /// 诊断必须靠独立定时器驱动，否则最需要日志的场景反而没日志
    @ObservationIgnored private var stallDiagTimer: Timer?
    /// seek 发出后完成回调还没回来时的起始时刻（就绪后 seek 卡住也要诊断）
    @ObservationIgnored private var seekPendingSince: Date?
    /// seek 卡住后重建播放器重试的次数（每会话上限 3 次防死循环）
    @ObservationIgnored private var stallRetries = 0
    /// seek 代次：重建重试后旧 seek 的完成回调晚到时不能清掉新 seek 的状态
    @ObservationIgnored private var seekGeneration = 0
    /// 当前在飞 seek 的流内目标（回调看门狗重发用）
    @ObservationIgnored private var seekTargetItemTime: Double?
    /// 起播落点复核：startPlayTime 的落点要等帧时钟接管后才可信，
    /// 先记下目标，tick 里帧流动后比对、偏了补精确 seek
    @ObservationIgnored private var landingCheck: (target: Double, since: Date)?
    /// seek 完成后延迟记录真实落点：完成回调那刻时钟被预置为目标，
    /// 当场读到的「实际」恒等于目标，必须等帧渲染后再读
    @ObservationIgnored private var landedLogTarget: (target: Double, since: Date)?
    /// 最近一次 loadChapter 的落点（全书秒），同落点 seek 在飞时去重
    @ObservationIgnored private var lastSeekTargetGlobal: Double = -1
    /// 位置推进定时器：KSPlayer 没有周期时间回调，自己读
    /// currentPlaybackTime 驱动 tick（章节边界/快照/心跳都靠它）
    @ObservationIgnored private var tickTimer: Timer?
    @ObservationIgnored private var sessionTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var lastSinkReport = Date.distantPast
    @ObservationIgnored private var lastSnapshotSave = Date.distantPast
    @ObservationIgnored private var chapterEndHandledFor: Int?

    private static let snapshotKey = "mangadock.listen.snapshot.v1"

    init(settings: ListenPlaybackSettingsStore, accountStore: ABSAccountStore,
         defaults: UserDefaults = .standard) {
        self.settings = settings
        self.accountStore = accountStore
        self.defaults = defaults
        self.effectiveSpeed = settings.global.speed
        configurePlayer()
        configureRemoteCommands()
    }

    deinit {
        stallDiagTimer?.invalidate()
        tickTimer?.invalidate()
        for token in sessionTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - 装配

    private func configurePlayer() {
        let center = NotificationCenter.default
        sessionTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] notice in
            guard let self else { return }
            MainActor.assumeIsolated { self.handleInterruption(notice) }
        })
        sessionTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main
        ) { [weak self] notice in
            guard let self else { return }
            MainActor.assumeIsolated { self.handleRouteChange(notice) }
        })
        // XMGO 真机修复：暂停时不立刻让出会话（音量条靠会话写入），
        // 退到后台时才让出；播放中不受影响。
        sessionTokens.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.deactivateSessionIfPaused() }
        })
    }

    private func configureRemoteCommands() {
        nowPlaying.onPlay = { [weak self] in self?.play() }
        nowPlaying.onPause = { [weak self] in self?.pause() }
        nowPlaying.onTogglePlayPause = { [weak self] in self?.togglePlayPause() }
        nowPlaying.onNextChapter = { [weak self] in self?.nextChapter() }
        nowPlaying.onPreviousChapter = { [weak self] in self?.previousChapter() }
        nowPlaying.onSeek = { [weak self] position in self?.seek(toGlobal: position) }
        nowPlaying.onRateChange = { [weak self] rate in self?.setSpeed(rate) }
        nowPlaying.onSkip = { [weak self] delta in self?.skip(by: delta) }
        nowPlaying.configure()
    }

    // MARK: - 开书

    /// 打开一本书并播放。startChapter 指定时从该章开头播（忽略断点）；
    /// 否则按服务器断点续播。
    func play(book: ABSBookDetail, account: ABSAccountStore.Account,
              startChapter: Int? = nil, resumeOverride: Double? = nil,
              explicitStart: Double? = nil) {
        endCurrentBook()
        epoch += 1
        let myEpoch = epoch
        bookId = book.id
        accountId = account.id
        bookTitle = book.title
        author = book.authorText
        duration = book.totalDuration
        chapters = []
        chapterIndex = 0
        position = 0
        state = .loading
        isBuffering = true
        errorMessage = nil
        statusMessage = nil
        wantsPlayback = true
        needsLoad = false
        pendingExplicitStart = nil
        stallRetries = 0
        seekPendingSince = nil
        seekTargetItemTime = nil
        landingCheck = nil
        landedLogTarget = nil
        refreshEffectiveSpeed()
        updateNowPlaying()

        guard let client = accountStore.client(for: account) else {
            failMessage("服务器地址无效")
            return
        }
        self.client = client
        coverURL = book.hasCover ? client.coverURL(itemId: book.id) : nil
        diag("listen", "开始播放 《\(book.title)》")

        Task { [weak self] in
            guard let self else { return }
            do {
                // 不再主动请求转码：FFmpeg 引擎 seek 精确，不需要
                // 转码兜底。只有服务器对个别不支持的格式自行返回
                // 转码流时才走 HLS（FFmpeg 同样能播），免得播不了。
                let session = try await client.play(
                    itemId: book.id,
                    deviceId: self.accountStore.deviceId,
                    forceTranscode: false)
                guard self.epoch == myEpoch, self.bookId == book.id else { return }
                let serverProgress = try? await client.progress(itemId: book.id)
                guard self.epoch == myEpoch, self.bookId == book.id else { return }

                self.sink.attach(client: client, sessionId: session.id)
                self.isTranscoded = session.isTranscoded
                self.duration = session.duration > 0 ? session.duration : book.totalDuration
                self.streams = session.audioTracks.sorted { $0.index < $1.index }.compactMap { track in
                    guard let url = client.streamURL(contentUrl: track.contentUrl) else { return nil }
                    return ListenTrackStream(index: track.index, startOffset: track.startOffset,
                                             duration: track.duration, url: url)
                }
                guard !self.streams.isEmpty else {
                    self.failMessage("服务器没有返回可播的音频流")
                    return
                }
                self.chapters = ListenChapterMath.buildChapters(
                    detailChapters: session.chapters.isEmpty ? book.media.chapters : session.chapters,
                    tracks: session.audioTracks,
                    totalDuration: self.duration,
                    bookTitle: book.title)
                diag("listen", "会话建立 《\(book.title)》 章节 \(self.chapters.count) 流 \(self.streams.count)\(session.isTranscoded ? "（转码）" : "（直链）") playMethod=\(session.playMethod) 首流 \(self.streams.first.map { ListenFailureDiagnostics.sanitized($0.url) } ?? "无") token=\(client.streamTokenDescription)")

                let start: Double
                if let explicitStart {
                    // 用户明确点的落点（点字幕行/拖进度）原样用，
                    // 不与服务器断点取大——取大是断点恢复的口径，
                    // 用在点选上会把落点顶回旧进度（2026-12-15 反馈）
                    start = min(max(0, explicitStart),
                                self.duration > 0 ? self.duration : explicitStart)
                } else if let startChapter, self.chapters.indices.contains(startChapter) {
                    start = self.chapters[startChapter].start
                } else {
                    // 本地快照（冷启动恢复）与服务器断点取较大者，已听完回 0
                    start = ABSResume.startTime(
                        playCurrentTime: max(session.currentTime, resumeOverride ?? 0),
                        serverProgress: serverProgress ?? nil)
                }
                self.sink.playbackStarted(bookId: book.id, position: start)
                self.loadChapter(containing: start, autoplay: true)
            } catch {
                guard self.epoch == myEpoch else { return }
                diag("listen", "开书失败 《\(book.title)》 \(error.localizedDescription)", level: .error)
                self.fail(error)
            }
        }
    }

    /// 冷启动恢复：只恢复展示与位置，流在第一次播放时重建 session。
    func restoreLastSession() {
        guard bookId == nil,
              let data = defaults.data(forKey: Self.snapshotKey),
              let snapshot = try? JSONDecoder().decode(ListenSnapshot.self, from: data),
              accountStore.accounts.contains(where: { $0.id == snapshot.accountId })
        else { return }
        accountId = snapshot.accountId
        bookId = snapshot.bookId
        bookTitle = snapshot.bookTitle
        author = snapshot.author
        coverURL = snapshot.coverURLString.flatMap(URL.init(string:))
        chapters = snapshot.chapters
        chapterIndex = min(max(snapshot.chapterIndex, 0), max(0, snapshot.chapters.count - 1))
        position = snapshot.position
        duration = snapshot.totalDuration
        needsLoad = true
        state = .paused
        refreshEffectiveSpeed()
        updateNowPlaying()
    }

    /// 停播并清空（删账号/切账号时用）。
    func stop() {
        stallDiagTimer?.invalidate()
        stallDiagTimer = nil
        tickTimer?.invalidate()
        tickTimer = nil
        seekPendingSince = nil
        seekTargetItemTime = nil
        landingCheck = nil
        landedLogTarget = nil
        pendingItemTime = nil
        endCurrentBook()
        epoch += 1
        wantsPlayback = false
        player?.shutdown()
        player = nil
        prefetchedPlayer?.player.shutdown()
        prefetchedPlayer = nil
        loadedStreamIndex = nil
        bookId = nil
        accountId = nil
        bookTitle = ""
        author = ""
        coverURL = nil
        chapters = []
        chapterIndex = 0
        position = 0
        duration = 0
        state = .idle
        isPlaying = false
        isBuffering = false
        statusMessage = nil
        errorMessage = nil
        cancelSleep()
        nowPlaying.clear()
        defaults.removeObject(forKey: Self.snapshotKey)
    }

    private func endCurrentBook() {
        guard let bookId else { return }
        saveSnapshot(force: true)
        sink.playbackEnded(bookId: bookId, position: position, duration: duration)
    }

    // MARK: - 传输控制

    func togglePlayPause() {
        if wantsPlayback { pause() } else { play() }
    }

    func play() {
        guard bookId != nil else { return }
        if needsLoad {
            let pending = pendingExplicitStart
            pendingExplicitStart = nil
            reopenSession(explicitStart: pending)
            return
        }
        wantsPlayback = true
        activateSessionAndPlay()
    }

    func pause() {
        wantsPlayback = false
        player?.pause()
        if state == .playing || state == .loading { state = .paused }
        isPlaying = false
        saveSnapshot(force: true)
        if let bookId {
            sink.playbackPaused(bookId: bookId, position: position, duration: duration)
        }
        updateNowPlaying()
    }

    func nextChapter() {
        guard hasBook else { return }
        if sleepPolicy.poll() {
            fireSleep()
            return
        }
        guard let target = ListenChapterMath.nextTarget(global: position, chapters: chapters) else {
            wantsPlayback = false
            player?.pause()
            state = .paused
            statusMessage = "已是最后一章"
            updateNowPlaying()
            return
        }
        seek(toGlobal: target, autoplay: true)
    }

    func previousChapter() {
        guard hasBook else { return }
        let target = ListenChapterMath.previousTarget(global: position, chapters: chapters)
        seek(toGlobal: target, autoplay: true)
    }

    func playChapter(_ index: Int) {
        guard chapters.indices.contains(index) else { return }
        seek(toGlobal: chapters[index].start, autoplay: true)
    }

    func skip(by delta: TimeInterval) {
        guard hasBook else { return }
        seek(toGlobal: position + delta, autoplay: wantsPlayback)
    }

    func seek(toGlobal seconds: Double) {
        seek(toGlobal: seconds, autoplay: wantsPlayback)
    }

    private func seek(toGlobal seconds: Double, autoplay: Bool) {
        guard hasBook, seconds.isFinite else { return }
        let target = min(max(0, seconds), duration > 0 ? duration : seconds)
        position = target
        seekSerial += 1
        chapterEndHandledFor = nil
        if needsLoad {
            chapterIndex = ListenChapterMath.chapterIndex(forGlobalTime: target, chapters: chapters)
            saveSnapshot(force: true)
            updateNowPlaying()
            if autoplay {
                reopenSession(explicitStart: target)
            } else {
                pendingExplicitStart = target
            }
            return
        }
        loadChapter(containing: target, autoplay: autoplay)
    }

    func retry() {
        guard hasBook else { return }
        needsLoad = true
        reopenSession()
    }

    // MARK: - 倍速与定时关闭

    var hasBookSpeed: Bool { settings.hasBookSpeed(bookId) }

    func setSpeed(_ value: Double) {
        settings.setSpeed(value, forBook: bookId)
        refreshEffectiveSpeed()
        if isPlaying {
            player?.playbackRate = Float(effectiveSpeed)
        }
        updateNowPlaying()
    }

    func setSleep(_ request: ListenSleepRequest) {
        let request = request.clamped()
        settings.setSleepPreset(request)
        sleepPolicy.arm(request)
        sleepRequest = sleepPolicy.request
        sleepWaitingForEnd = false
        sleepRemaining = sleepPolicy.remaining
        statusMessage = nil
    }

    func cancelSleep() {
        sleepPolicy.cancel()
        sleepRequest = nil
        sleepWaitingForEnd = false
        sleepRemaining = nil
    }

    private func fireSleep() {
        cancelSleep()
        wantsPlayback = false
        player?.pause()
        state = .paused
        isPlaying = false
        statusMessage = "定时关闭，已暂停"
        saveSnapshot(force: true)
        if let bookId {
            sink.playbackPaused(bookId: bookId, position: position, duration: duration)
        }
        updateNowPlaying()
    }

    // MARK: - 章节加载（偏移模式核心）

    private func reopenSession(explicitStart: Double? = nil) {
        guard let bookId, let accountId,
              let account = accountStore.accounts.first(where: { $0.id == accountId })
        else { return }
        let resumeAt = position
        let title = bookTitle
        Task { [weak self] in
            guard let self, let client = self.accountStore.client(for: account) else { return }
            do {
                let detail = try await client.item(id: bookId)
                guard self.bookId == bookId else { return }
                self.play(book: detail, account: account,
                          resumeOverride: resumeAt > 0 ? resumeAt : nil,
                          explicitStart: explicitStart)
                _ = title
            } catch {
                guard self.bookId == bookId else { return }
                self.fail(error)
            }
        }
    }

    /// 定位到包含 global 的章节：同流只 seek，跨流换 item。
    private func loadChapter(containing global: Double, autoplay: Bool) {
        guard !chapters.isEmpty, !streams.isEmpty else { return }
        let targetChapter = ListenChapterMath.chapterIndex(forGlobalTime: global, chapters: chapters)
        let chapter = chapters[targetChapter]
        chapterIndex = targetChapter
        chapterEndHandledFor = nil
        wantsPlayback = autoplay
        errorMessage = nil
        statusMessage = nil
        position = global
        refreshEffectiveSpeed()

        let stream = streams[chapter.trackIndex]
        let itemTime = ListenChapterMath.itemTime(global: global, trackStartOffset: stream.startOffset)
        // 同一落点的 seek 还在飞时不重复发：边界抖动或连点会让
        // loadChapter 以同一目标连环触发，每次重发 seek 都打断
        // 上一次（3.20 seek 风暴的放大器，滞回已修根源，这里留守卫）
        if loadedStreamIndex == chapter.trackIndex, player != nil,
           seekPendingSince != nil, abs(global - lastSeekTargetGlobal) < 0.5 {
            return
        }
        lastSeekTargetGlobal = global
        landedLogTarget = nil
        if loadedStreamIndex == chapter.trackIndex, let player {
            if player.isReadyToPlay {
                // 清掉还没消费的起播落点：就绪回调晚到时若还拿旧
                // pending 比对，会把这次点选顶回旧目标
                pendingItemTime = nil
                landingCheck = nil
                seekInternal(to: itemTime, thenPlay: autoplay)
            } else {
                pendingItemTime = itemTime
            }
        } else {
            state = .loading
            isBuffering = true
            adoptPlayer(forStreamIndex: chapter.trackIndex, startTime: itemTime)
        }
        diag("listen", "切章 《\(bookTitle)》 第\(targetChapter + 1)章 \(chapter.title) 目标=\(Int(global))s 流内=\(Int(itemTime))s 流起点=\(Int(stream.startOffset))s \(isTranscoded ? "转码" : "直链")")
        saveSnapshot(force: true)
        updateNowPlaying()
        maybePrefetchNextStream()
    }

    /// 给一条流装上播放器：预加载好的直接接管，否则新建。
    /// startTime 走 KSOptions.startPlayTime，FFmpeg 打开时就定位
    /// 到目标（精确 seek），不用等就绪再 seek。
    private func adoptPlayer(forStreamIndex streamIndex: Int, startTime: Double) {
        // 旧播放器的 seek 状态作废：它的完成回调可能永不来，
        // seekPendingSince 留着会让新播放器的位置一直冻住
        seekGeneration += 1
        seekPendingSince = nil
        seekTargetItemTime = nil
        landingCheck = nil
        landedLogTarget = nil
        player?.shutdown()
        let stream = streams[streamIndex]
        if let pre = prefetchedPlayer, pre.streamIndex == streamIndex {
            player = pre.player
            prefetchedPlayer = nil
            loadedStreamIndex = streamIndex
            pendingItemTime = startTime
            if pre.player.isReadyToPlay {
                playerDidBecomeReady()
            }
        } else {
            prefetchedPlayer?.player.shutdown()
            prefetchedPlayer = nil
            player = makeKSPlayer(url: stream.url, startTime: startTime)
            loadedStreamIndex = streamIndex
            pendingItemTime = startTime
        }
        startTickTimer()
        startStallDiagTimer()
    }

    private func makeKSPlayer(url: URL, startTime: Double) -> KSMEPlayer {
        let options = KSOptions()
        // 精确 seek 是换引擎的全部理由：跳到关键帧后解码到目标帧
        options.isAccurateSeek = true
        options.videoDisable = true
        // 远程控制我们自己管（NowPlaying），KSPlayer 别再注册一份
        options.registerRemoteControll = false
        options.isSeekedAutoPlay = false
        options.startPlayTime = startTime
        options.preferredForwardBufferDuration = 10
        options.maxBufferDuration = 60
        options.userAgent = "MangaDock"
        let player = KSMEPlayer(url: url, options: options)
        // KSMEPlayer init 会把音频会话改成 .moviePlayback 并激活，
        // 盖掉我们真机验过的 .spokenAudio 口径；建完立刻改回来，
        // 并记下会话已激活，退后台时暂停态才能正常让出
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        sessionActive = true
        player.delegate = self
        player.playbackRate = Float(effectiveSpeed)
        player.prepareToPlay()
        return player
    }

    /// 多文件书：提前把下一条流的播放器建好并开始加载，
    /// 章末切换直接接管，不等打开。
    private func maybePrefetchNextStream() {
        guard settings.preloadNext, wantsPlayback,
              let chapter = currentChapter,
              chapter.trackIndex + 1 < streams.count else { return }
        let nextIndex = chapter.trackIndex + 1
        if let pre = prefetchedPlayer, pre.streamIndex != nextIndex {
            pre.player.shutdown()
            prefetchedPlayer = nil
        }
        guard prefetchedPlayer == nil else { return }
        prefetchedPlayer = (nextIndex, makeKSPlayer(url: streams[nextIndex].url, startTime: 0))
    }

    /// 播放器就绪（delegate 与预加载接管共用）：核对时长，
    /// 先按 startPlayTime 的落点起播，落点复核留到 tick。
    private func playerDidBecomeReady() {
        guard let player else { return }
        diag("listen", "播放器就绪 \(isTranscoded ? "转码" : "直链") 时长=\(Self.safeIntSeconds(player.duration))s 可播到=\(Self.safeIntSeconds(player.playableTime))s")
        checkSeekReliability()
        if let pendingItemTime {
            self.pendingItemTime = nil
            // 不在就绪回调里立刻 seek：KSPlayer 的 isReadyToPlay 在
            // 源打开（.opened）时就置位，此时 MEPlayerItem.seek 只
            // 处理 .reading/.paused/.finished/.seeking，.opened 时发
            // 的 seek 被静默丢弃、完成回调永不来（2026-12-15 15:51
            // 真机日志实锤：seek 开始后 17 秒无完成、位置冻住）。
            // 先起播，等帧时钟接管后在 tick 里复核落点补精确 seek。
            landingCheck = (target: pendingItemTime, since: Date())
        }
        if wantsPlayback {
            activateSessionAndPlay()
        }
    }

    /// 流时长核对只记日志（FFmpeg 时长来自帧扫描，本应与服务器一致）。
    private func checkSeekReliability() {
        guard let player,
              let loadedStreamIndex, streams.indices.contains(loadedStreamIndex)
        else { return }
        let itemDuration = player.duration
        let streamDuration = streams[loadedStreamIndex].duration
        guard itemDuration.isFinite, itemDuration > 0, streamDuration > 0 else { return }
        let mismatch = abs(itemDuration - streamDuration)
        diag("listen", "流时长核对 播放器=\(Int(itemDuration))s 服务器=\(Int(streamDuration))s 差=\(Int(mismatch))s")
    }

    /// 播放失败统一处理：先把诊断细节记进日志（错误域/码、脱敏地址、
    /// 直链/转码、token 形态），最后给用户中文文案。
    private func handlePlaybackFailure(error: Error?, interrupted: Bool) {
        let nsError = error as NSError?
        let notFound = ListenFailureDiagnostics.isNotFound(
            statusCode: nil,
            errorDomain: nsError?.domain ?? "",
            errorCode: nsError?.code ?? 0,
            description: error?.localizedDescription ?? "")
        let streamText = loadedStreamIndex.map { "流\($0 + 1)/\(streams.count)" } ?? "无流"
        let uriText = loadedStreamIndex.flatMap {
            streams.indices.contains($0) ? ListenFailureDiagnostics.sanitized(streams[$0].url) : nil
        } ?? "无"
        diag("listen", "\(interrupted ? "播放中断" : "播放器加载失败") 《\(bookTitle)》 \(streamText) \(isTranscoded ? "转码" : "直链") 域=\(nsError?.domain ?? "-") 码=\(nsError?.code ?? 0) \(error?.localizedDescription ?? "") 地址=\(uriText) token=\(client?.streamTokenDescription ?? "-") 位置=\(Int(position))s", level: .error)

        if interrupted, !notFound {
            failMessage("音频读取中断，请重试")
        } else {
            failMessage(ListenFailureDiagnostics.userMessage(notFound: notFound, transcoded: isTranscoded))
        }
    }

    /// 字幕同步需要准确定位：FFmpeg 引擎 seek 精确到帧，
    /// 不再需要转码/缓存兜底，这里只记一行日志留痕。
    func setSubtitleAccuracyNeeded(_ needed: Bool) {
        guard needed else { return }
        diag("listen", "字幕已加载，FFmpeg 精确 seek 《\(bookTitle)》")
    }

    // MARK: - 章末推进

    private func handleChapterEnd() {
        guard let chapter = currentChapter else { return }
        guard chapterEndHandledFor != chapter.index else { return }
        chapterEndHandledFor = chapter.index

        if sleepPolicy.onChapterEnd() {
            fireSleep()
            return
        }
        if chapterIndex + 1 < chapters.count {
            loadChapter(containing: chapters[chapterIndex + 1].start, autoplay: true)
            return
        }
        concludeBook()
    }

    private func concludeBook() {
        diag("listen", "全书播完 《\(bookTitle)》")
        wantsPlayback = false
        player?.pause()
        state = .ended
        isPlaying = false
        position = duration
        statusMessage = "已听完"
        if let bookId {
            sink.playbackFinished(bookId: bookId, duration: duration)
        }
        saveSnapshot(force: true)
        updateNowPlaying()
    }

    // MARK: - Tick

    /// 卡住诊断定时器（墙钟驱动）：起播前卡住时位置不推进，
    /// tick 虽然在跑但看不出卡在哪；就绪后 seek 卡住同理。
    private func startStallDiagTimer() {
        stallDiagTimer?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.diagnoseStallIfNeeded() }
        }
        RunLoop.main.add(timer, forMode: .common)
        stallDiagTimer = timer
    }

    private func startTickTimer() {
        tickTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    /// 播放器长时间没推进时把状态摘出来写进运行日志：打开流失败、
    /// seek 到未生成分片（转码）、网络读不动，表面都是「转圈」，
    /// 不摘状态无从下手。
    private func diagnoseStallIfNeeded() {
        guard let player else {
            bufferingDiagSince = nil
            return
        }
        let waitingForReady = !player.isReadyToPlay
        let waitingForSeek = seekPendingSince != nil
        guard waitingForReady || waitingForSeek else {
            bufferingDiagSince = nil
            return
        }
        let now = Date()
        if bufferingDiagSince == nil {
            bufferingDiagSince = now
            lastBufferingDiag = now
            return
        }
        // seek 完成回调看门狗：被丢弃的 seek 回调永不来。真在 seek
        // 时 currentPlaybackTime 恒等于目标（MEPlayerItem 在
        // .seeking 态直接返回 seekTime）；被丢弃时它返回帧时钟、
        // 与目标差开。超 3 秒且位置不在目标就重发（此时源已进入
        // .reading，重发必被接受）；20 秒重建兜底不变。合法的慢
        // seek（真机 3–7 秒）位置恒等于目标，不会误触发。
        if let seekPendingSince, let seekTargetItemTime,
           now.timeIntervalSince(seekPendingSince) > 3,
           abs(player.currentPlaybackTime - seekTargetItemTime) > 0.5 {
            diag("listen", "seek无回调，重发 目标=\(Int(seekTargetItemTime))s 当前=\(Int(player.currentPlaybackTime))s", level: .warn)
            seekInternal(to: seekTargetItemTime, thenPlay: wantsPlayback)
            return
        }
        guard let since = bufferingDiagSince,
              now.timeIntervalSince(since) > 8,
              let last = lastBufferingDiag,
              now.timeIntervalSince(last) > 8 else { return }
        lastBufferingDiag = now
        let phase = waitingForSeek ? "等待seek完成" : "等待起播"
        diag("listen",
             "\(phase) \(Int(now.timeIntervalSince(since)))s \(isTranscoded ? "转码" : "直链") 播放状态=\(player.playbackState.rawValue) 加载状态=\(player.loadState.rawValue) 当前=\(Self.safeIntSeconds(player.currentPlaybackTime))s 可播到=\(Self.safeIntSeconds(player.playableTime))s 缓冲=\(lastBufferingProgress)%",
             level: .warn)
        recoverStallIfNeeded(waitingSince: since, now: now)
    }

    /// seek 卡住自愈：卡住超 20 秒就重建播放器从当前位置再开
    /// （转码时服务器已在目标附近生成分片，重开大概率直接命中；
    /// 直链时多半是连接死了，重开换新连接）。每会话最多 3 次。
    private func recoverStallIfNeeded(waitingSince: Date, now: Date) {
        guard seekPendingSince != nil,
              now.timeIntervalSince(waitingSince) > 20,
              stallRetries < 3,
              let loadedStreamIndex, streams.indices.contains(loadedStreamIndex)
        else { return }
        stallRetries += 1
        diag("listen", "seek卡住，重建播放重试 第\(stallRetries)次 目标=\(Int(position))s", level: .warn)
        bufferingDiagSince = nil
        seekPendingSince = nil
        let stream = streams[loadedStreamIndex]
        adoptPlayer(
            forStreamIndex: loadedStreamIndex,
            startTime: ListenChapterMath.itemTime(global: position, trackStartOffset: stream.startOffset))
    }

    private func tick() {
        sleepRemaining = sleepPolicy.remaining
        sleepWaitingForEnd = sleepPolicy.waitingForEnd
        guard let player, player.isReadyToPlay,
              let loadedStreamIndex, streams.indices.contains(loadedStreamIndex)
        else { return }
        let itemSeconds = player.currentPlaybackTime
        guard itemSeconds.isFinite, itemSeconds >= 0 else { return }
        let stream = streams[loadedStreamIndex]
        let global = ListenChapterMath.globalTime(itemTime: itemSeconds,
                                                  trackStartOffset: stream.startOffset)
        // seek 在飞时播放器位置还没落到目标，先不写回 position，
        // 免得字幕高亮跳回旧位置
        if seekPendingSince == nil {
            position = min(global, duration > 0 ? duration : global)
        }
        // 起播落点复核：帧真正流动后时钟才来自实际帧时间戳，
        // 这时比对才可信；偏超 0.5 秒补一次精确 seek（帧丢弃对齐）
        if let landingCheck, seekPendingSince == nil,
           player.playbackState == .playing, player.loadState == .playable,
           Date().timeIntervalSince(landingCheck.since) > 0.6 {
            self.landingCheck = nil
            if abs(itemSeconds - landingCheck.target) > 0.5 {
                diag("listen", "起播落点偏差 目标=\(String(format: "%.1f", landingCheck.target))s 实际=\(String(format: "%.1f", itemSeconds))s，补精确seek", level: .warn)
                seekInternal(to: landingCheck.target, thenPlay: wantsPlayback)
                return
            }
        }
        // seek 落点复核日志：完成回调那刻时钟被预置为目标，
        // 播起来 0.8 秒后读到的才是帧时钟的真实落点
        if let landedLogTarget, seekPendingSince == nil, isPlaying,
           Date().timeIntervalSince(landedLogTarget.since) > 0.8 {
            self.landedLogTarget = nil
            diag("listen", "seek落点复核 目标=\(String(format: "%.1f", landedLogTarget.target))s 实际=\(String(format: "%.1f", itemSeconds))s",
                 level: abs(itemSeconds - landedLogTarget.target) <= 0.5 ? .info : .warn)
        }
        refreshEffectiveSpeed()
        if isPlaying, abs(Double(player.playbackRate) - effectiveSpeed) > 0.001 {
            player.playbackRate = Float(effectiveSpeed)
        }

        // 章节边界：单文件书靠这里推进（流不会自己播完）；
        // 多文件书章末与流末重合，item 播完通知也会到，靠 handled 标记防重复。
        // 必须已在本章内推进超过 1 秒才算到章末：seek 恰好落在章首时
        // 报告时间会在边界两侧抖动（3000.0 落点报 2999.9x），不加这条
        // 会被误判成上一章播完、反复重载本章形成 seek 风暴（3.20 实测）。
        if let chapter = currentChapter, wantsPlayback,
           global > chapter.start + 1.0,
           global >= min(chapter.end, stream.endOffset) - 0.25,
           chapterEndHandledFor != chapter.index {
            handleChapterEnd()
            return
        }
        // 手动 seek 后跨章：同步章节下标。边界 0.5 秒内不翻章，
        // 同样防落点抖动让章节下标来回翻、连带清掉 handled 标记。
        let actualChapter = ListenChapterMath.chapterIndex(forGlobalTime: global, chapters: chapters)
        if actualChapter != chapterIndex, chapters.indices.contains(actualChapter),
           chapters.indices.contains(chapterIndex) {
            let boundary = actualChapter > chapterIndex
                ? chapters[actualChapter].start
                : chapters[chapterIndex].start
            if abs(global - boundary) > 0.5 {
                chapterIndex = actualChapter
                chapterEndHandledFor = nil
            }
        }

        if wantsPlayback, sleepPolicy.poll() {
            fireSleep()
            return
        }
        if isPlaying {
            saveSnapshot()
            if Date().timeIntervalSince(lastSinkReport) >= 15, let bookId {
                lastSinkReport = Date()
                sink.playbackProgress(bookId: bookId, position: position, duration: duration)
            }
        }
        updateNowPlaying()
    }

    // MARK: - 音频会话（XMGO 真机行为原样带）

    private func activateSessionAndPlay() {
        guard !interrupted, let player, player.isReadyToPlay,
              pendingItemTime == nil else { return }
        do {
            if !sessionActive {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio)
                try session.setActive(true)
                sessionActive = true
            }
        } catch {
            diag("listen", "无法启用音频输出 \(error.localizedDescription)", level: .error)
            failMessage("无法启用音频输出")
            return
        }
        player.playbackRate = Float(effectiveSpeed)
        player.play()
        syncPlayState()
    }

    /// 音量条首次触摸时激活会话（冷启动暂停态下音量写入靠它）。
    func activateSessionForVolume() {
        guard !interrupted, !sessionActive else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            sessionActive = true
        } catch {
            // 静默：音量拖动不该弹错误
        }
    }

    func deactivateSessionIfPaused() {
        guard !wantsPlayback else { return }
        deactivateSession()
    }

    private func deactivateSession() {
        guard sessionActive else { return }
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation)
        sessionActive = false
    }

    private func handleInterruption(_ notice: Notification) {
        guard let raw = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            interrupted = true
            sessionActive = false
            player?.pause()
            syncPlayState()
        case .ended:
            interrupted = false
            let options = AVAudioSession.InterruptionOptions(
                rawValue: notice.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            if options.contains(.shouldResume), wantsPlayback {
                activateSessionAndPlay()
            } else if !options.contains(.shouldResume) {
                wantsPlayback = false
            }
            syncPlayState()
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ notice: Notification) {
        guard let raw = notice.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable
        else { return }
        wantsPlayback = false
        player?.pause()
        deactivateSession()
        syncPlayState()
    }

    // MARK: - 辅助

    /// 秒数转 Int 的安全版：HLS 时长/可seek范围可能是 inf/NaN，
    /// 直接 Int() 会崩，日志里统一记 -1
    private static func safeIntSeconds(_ seconds: Double) -> Int {
        seconds.isFinite ? Int(seconds) : -1
    }

    private func seekInternal(to seconds: Double, thenPlay: Bool) {
        guard let player else { return }
        seekGeneration += 1
        let generation = seekGeneration
        seekPendingSince = Date()
        seekTargetItemTime = max(0, seconds)
        landedLogTarget = nil
        diag("listen", "seek 开始 目标=\(Int(seconds))s \(isTranscoded ? "转码" : "直链")")
        player.seek(time: max(0, seconds)) { [weak self] finished in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard self.seekGeneration == generation else { return }
                self.seekPendingSince = nil
                self.seekTargetItemTime = nil
                self.seekLandedSerial += 1
                // 落点不在这里读：完成回调那刻时钟被预置为目标，
                // 读到的恒等于目标（旧日志「实际」恒等于目标就是
                // 这个原因）。真实落点由 tick 在帧流动后记
                // 「seek落点复核」行；finished=false 说明 seek 被
                // 打断/没真正落点，单独标 warn。
                if finished {
                    self.stallRetries = 0
                    self.landedLogTarget = (target: max(0, seconds), since: Date())
                }
                diag("listen", "seek 完成=\(finished) 目标=\(String(format: "%.1f", seconds))s \(self.isTranscoded ? "转码" : "直链")",
                     level: finished ? .info : .warn)
                if thenPlay, self.wantsPlayback {
                    self.activateSessionAndPlay()
                } else {
                    // KSPlayer seek 后 playbackState 停在 .seeking，
                    // 暂停态 seek 不补 pause() 状态会一直挂着
                    self.player?.pause()
                }
                self.syncPlayState()
            }
        }
    }

    private func syncPlayState() {
        guard let player else { return }
        switch player.playbackState {
        case .playing:
            isPlaying = true
            isBuffering = player.loadState == .loading
            if state == .loading || state == .paused { state = .playing }
        case .seeking:
            isBuffering = true
            isPlaying = false
        case .paused, .stopped, .finished, .idle:
            isPlaying = false
            // 换流途中的瞬态 paused 不能清掉加载中的缓冲标记，
            // 否则播放图标会闪（XMGO 真机守卫，同理保留）
            if state != .loading || !wantsPlayback { isBuffering = false }
            if state == .playing || state == .loading { state = .paused }
        }
        updateNowPlaying()
    }

    private func fail(_ error: Error) {
        if let absError = error as? ABSClient.ABSError {
            failMessage(absError.localizedDescription)
        } else {
            failMessage(error.localizedDescription)
        }
    }

    private func failMessage(_ message: String) {
        epoch += 1
        wantsPlayback = false
        player?.pause()
        state = .failed
        isPlaying = false
        isBuffering = false
        errorMessage = message
        updateNowPlaying()
    }

    private func refreshEffectiveSpeed() {
        effectiveSpeed = settings.speed(forBook: bookId)
    }

    private func updateNowPlaying() {
        // 锁屏与播放页同口径：显示当前章的位置/时长，不显示整本
        let hasChapter = currentChapter != nil && chapterDuration > 0
        nowPlaying.update(
            bookId: bookId,
            bookTitle: bookTitle,
            author: author,
            chapterTitle: currentChapter?.title ?? bookTitle,
            coverURL: coverURL,
            isPlaying: isPlaying,
            rate: effectiveSpeed,
            position: hasChapter ? chapterPosition : position,
            duration: hasChapter ? chapterDuration : duration,
            canNext: canNextChapter,
            canPrevious: canPreviousChapter)
    }

    // MARK: - 快照

    private func saveSnapshot(force: Bool = false) {
        guard let bookId, let accountId, !chapters.isEmpty else { return }
        if !force, Date().timeIntervalSince(lastSnapshotSave) < 5 { return }
        lastSnapshotSave = Date()
        let snapshot = ListenSnapshot(
            accountId: accountId, bookId: bookId, bookTitle: bookTitle,
            author: author, coverURLString: coverURL?.absoluteString,
            chapters: chapters, chapterIndex: chapterIndex,
            position: position, totalDuration: duration)
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.snapshotKey)
        }
    }
}

// MARK: - KSPlayer 回调

extension ListenPlayerEngine: MediaPlayerDelegate {

    /// 预加载的播放器也会回调，未被接管前一律忽略
    private func isCurrent(_ player: some MediaPlayerProtocol) -> Bool {
        (player as? KSMEPlayer) === self.player
    }

    func readyToPlay(player: some MediaPlayerProtocol) {
        guard isCurrent(player) else { return }
        playerDidBecomeReady()
    }

    func changeLoadState(player: some MediaPlayerProtocol) {
        guard isCurrent(player) else { return }
        syncPlayState()
    }

    func changeBuffering(player: some MediaPlayerProtocol, progress: Int) {
        guard isCurrent(player) else { return }
        lastBufferingProgress = progress
        if wantsPlayback, progress < 100, player.loadState == .loading {
            isBuffering = true
        }
    }

    func playBack(player: some MediaPlayerProtocol, loopCount: Int) {
        // 不开循环播放，这个回调不会来
    }

    func finish(player: some MediaPlayerProtocol, error: Error?) {
        guard isCurrent(player) else { return }
        if let error {
            handlePlaybackFailure(error: error, interrupted: false)
        } else {
            // 一条流播完：多文件书 = 本章结束；单文件书 = 全书结束
            handleChapterEnd()
        }
    }
}
