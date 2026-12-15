import AVFoundation
import Foundation
import Observation
import UIKit

/// 有声书播放引擎：XMGO 的 PlayerEngine 移植改造。
/// 原样保留真机验过的部分：音频会话激活/让出时机、音量条修复、
/// 缓冲状态守卫、打断与路由变化处理、epoch 竞态防护、定时关闭。
/// 改造点：队列从「一集一个 Track」换成「一本书的章节表」——
/// 多文件书切章 = 换流，单文件书切章 = 同一条流内 seek（章节偏移模式）；
/// 解析从「每集 resolve」换成「开书建 ABS session 拿全部流」；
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
    @ObservationIgnored private let player = AVPlayer()
    @ObservationIgnored private let defaults: UserDefaults

    @ObservationIgnored private var client: ABSClient?
    @ObservationIgnored private var accountId: String?
    @ObservationIgnored private var streams: [ListenTrackStream] = []
    @ObservationIgnored private var loadedStreamIndex: Int?
    @ObservationIgnored private var prefetched: (streamIndex: Int, item: AVPlayerItem, isLocal: Bool)?
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var wantsPlayback = false
    /// 当前 item 是否来自本地章节缓存（本地文件逐帧 seek，定位准确）
    private(set) var isLocalFile = false
    /// 正在下载的章节缓存任务，按流序号去重
    @ObservationIgnored private var cacheTasks: [Int: Task<Void, Never>] = [:]
    /// 章节缓存下载失败的自动重试次数（每流每会话最多重试一次）
    @ObservationIgnored private var cacheRetryCounts: [Int: Int] = [:]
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
    /// 转码 seek 卡住后重建 item 重试的次数（每会话上限 3 次防死循环）
    @ObservationIgnored private var transcodeStallRetries = 0
    /// seek 代次：重建重试后旧 seek 的完成回调晚到时不能清掉新 seek 的状态
    @ObservationIgnored private var seekGeneration = 0
    /// 最近一次 loadChapter 的落点（全书秒），同落点 seek 在飞时去重
    @ObservationIgnored private var lastSeekTargetGlobal: Double = -1
    @ObservationIgnored private var pendingGlobalStart: TimeInterval?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var itemTokens: [NSObjectProtocol] = []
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
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        for token in itemTokens + sessionTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - 装配

    private func configurePlayer() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.tick() }
        }
        timeControlObservation = player.observe(
            \.timeControlStatus, options: [.new]
        ) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                MainActor.assumeIsolated { self.syncPlayState() }
            }
        }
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
        transcodeStallRetries = 0
        seekPendingSince = nil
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
                // 不再主动请求转码：定位准确靠章节本地缓存（本地文件
                // 逐帧 seek）。只有服务器对个别不支持的格式自行返回
                // 转码流时才走 HLS，那条被动路径保留免得播不了。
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
                                             duration: track.duration, url: url,
                                             fileExtension: ListenChapterCache.fileExtension(forMimeType: track.mimeType))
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
        seekPendingSince = nil
        endCurrentBook()
        epoch += 1
        wantsPlayback = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        loadedStreamIndex = nil
        prefetched = nil
        isLocalFile = false
        for task in cacheTasks.values { task.cancel() }
        cacheTasks = [:]
        cacheRetryCounts = [:]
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
        player.pause()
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
            player.pause()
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
            player.rate = Float(effectiveSpeed)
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
        player.pause()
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
        // 上一次、服务器也跟着反复重置转码（3.20 seek 风暴的放大器）
        if loadedStreamIndex == chapter.trackIndex, player.currentItem != nil,
           seekPendingSince != nil, abs(global - lastSeekTargetGlobal) < 0.5 {
            return
        }
        lastSeekTargetGlobal = global
        if loadedStreamIndex == chapter.trackIndex, player.currentItem != nil {
            // 本地缓存已下好但还在播远程 item：先切本地再定位
            if !isLocalFile, cachedFileURL(for: stream) != nil {
                swapToLocalFile(streamIndex: chapter.trackIndex)
            }
            if player.currentItem?.status == .readyToPlay {
                seekInternal(to: itemTime, thenPlay: autoplay)
            } else {
                pendingGlobalStart = global
            }
        } else {
            state = .loading
            isBuffering = true
            let item: AVPlayerItem
            // 预取的远程 item 不能压过已下好的本地缓存：预取在章首就
            // 建好，缓存通常几秒后才下完，若按预取优先切章会整章播
            // 远程、定位又不准（3.22 复查发现）。缓存已就绪时用本地。
            if let pre = prefetched, pre.streamIndex == chapter.trackIndex,
               pre.isLocal || cachedFileURL(for: stream) == nil {
                item = pre.item
                isLocalFile = pre.isLocal
                prefetched = nil
            } else if let localURL = cachedFileURL(for: stream) {
                item = AVPlayerItem(url: localURL)
                isLocalFile = true
            } else {
                item = makeItem(url: stream.url)
                isLocalFile = false
            }
            attachItemObservers(item)
            player.replaceCurrentItem(with: item)
            loadedStreamIndex = chapter.trackIndex
            if !isLocalFile {
                ensureCached(streamIndex: chapter.trackIndex)
            }
            if isTranscoded {
                // 转码不等就绪、立刻定位：ABS 的转码从保存进度附近
                // 开始生成分片，播放器若先拉第 0 段等就绪，服务器会
                // 把转码重置回开头，随后 seek 到目标段又触发一次重置
                // 并回 404，两次重置叠加就一直起不来。就绪前直接
                // seek，播放器会先拉目标段，与服务器生成位置对齐
                pendingGlobalStart = nil
                seekInternal(to: itemTime, thenPlay: autoplay)
            } else {
                pendingGlobalStart = global
            }
        }
        diag("listen", "切章 《\(bookTitle)》 第\(targetChapter + 1)章 \(chapter.title) 目标=\(Int(global))s 流内=\(Int(itemTime))s 流起点=\(Int(stream.startOffset))s \(isTranscoded ? "转码" : "直链")")
        saveSnapshot(force: true)
        updateNowPlaying()
        maybePrefetchNextStream()
    }

    /// 多文件书：提前把下一条流的 item 建好，章末切换不等网络；
    /// 同时把下一条流的文件下进本地缓存，切过去直接本地播。
    private func maybePrefetchNextStream() {
        guard settings.preloadNext, wantsPlayback,
              let chapter = currentChapter,
              chapter.trackIndex + 1 < streams.count else { return }
        let nextIndex = chapter.trackIndex + 1
        ensureCached(streamIndex: nextIndex)
        // 预取 item 过期就丢弃重建：切到别的章后旧预取对不上新
        // 下一章；远程预取在缓存下好后也要换成本地 item，
        // 否则章末切换用的还是远程那份
        if let pre = prefetched,
           pre.streamIndex != nextIndex
               || (!pre.isLocal && cachedFileURL(for: streams[nextIndex]) != nil) {
            prefetched = nil
        }
        guard prefetched == nil else { return }
        let item: AVPlayerItem
        let isLocal: Bool
        if let localURL = cachedFileURL(for: streams[nextIndex]) {
            item = AVPlayerItem(url: localURL)
            isLocal = true
        } else {
            item = makeItem(url: streams[nextIndex].url)
            isLocal = false
        }
        item.asset.loadValuesAsynchronously(forKeys: ["playable"]) {}
        prefetched = (nextIndex, item, isLocal)
    }

    /// 建播放 item：带 Authorization 头，HLS 分片请求才有鉴权
    /// （播放列表 URL 上的 ?token= 不会传递到分片）。
    private func makeItem(url: URL) -> AVPlayerItem {
        if let header = client?.streamingAuthorizationHeader {
            let asset = AVURLAsset(
                url: url,
                options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": header]])
            return AVPlayerItem(asset: asset)
        }
        return AVPlayerItem(url: url)
    }

    private func attachItemObservers(_ item: AVPlayerItem) {
        startStallDiagTimer()
        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.initial, .new]) {
            [weak self, weak item] _, _ in
            DispatchQueue.main.async {
                guard let self, let item else { return }
                MainActor.assumeIsolated { self.itemStatusChanged(item) }
            }
        }
        for token in itemTokens { NotificationCenter.default.removeObserver(token) }
        itemTokens.removeAll()
        let center = NotificationCenter.default
        itemTokens.append(center.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self, weak item] _ in
            guard let self, let item, self.player.currentItem === item else { return }
            MainActor.assumeIsolated { self.itemDidPlayToEnd() }
        })
        itemTokens.append(center.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self, weak item] note in
            guard let self, let item, self.player.currentItem === item else { return }
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated { self.handlePlaybackFailure(item: item, error: error, interrupted: true) }
        })
        itemTokens.append(center.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self, weak item] _ in
            guard let self, let item, self.player.currentItem === item else { return }
            let event = item.errorLog()?.events.last
            let detail = event.map {
                " 状态=\($0.errorStatusCode) \($0.errorComment ?? "")"
            } ?? ""
            diag("listen", "播放卡住（缓冲中断）\(detail)", level: .warn)
        })
    }

    private func itemStatusChanged(_ item: AVPlayerItem) {
        guard player.currentItem === item else { return }
        switch item.status {
        case .failed:
            handlePlaybackFailure(item: item, error: item.error, interrupted: false)
        case .readyToPlay:
            let seekableEnd = item.seekableTimeRanges.last.map {
                Self.safeIntSeconds(CMTimeRangeGetEnd($0.timeRangeValue).seconds)
            } ?? -1
            diag("listen", "播放器就绪 \(isTranscoded ? "转码" : "直链") 时长=\(Self.safeIntSeconds(item.duration.seconds))s 可seek到=\(seekableEnd)s")
            checkSeekReliability(item)
            if let pendingGlobalStart {
                self.pendingGlobalStart = nil
                let stream = streams[loadedStreamIndex ?? 0]
                seekInternal(
                    to: ListenChapterMath.itemTime(global: pendingGlobalStart,
                                                   trackStartOffset: stream.startOffset),
                    thenPlay: wantsPlayback)
            } else if wantsPlayback {
                activateSessionAndPlay()
            }
        default:
            break
        }
    }

    /// 流时长核对只记日志：远程 MP3 的估算偏差是点行不准的成因，
    /// 现在靠章节本地缓存解决（本地文件逐帧 seek），不再切转码。
    private func checkSeekReliability(_ item: AVPlayerItem) {
        guard !isTranscoded, !isLocalFile,
              let loadedStreamIndex, streams.indices.contains(loadedStreamIndex)
        else { return }
        let itemDuration = item.duration.seconds
        let streamDuration = streams[loadedStreamIndex].duration
        guard itemDuration.isFinite, itemDuration > 0, streamDuration > 0 else { return }
        let mismatch = abs(itemDuration - streamDuration)
        diag("listen", "流时长核对 播放器=\(Int(itemDuration))s 服务器=\(Int(streamDuration))s 差=\(Int(mismatch))s")
    }

    private func itemDidPlayToEnd() {
        // 一条流播完：多文件书 = 本章结束；单文件书 = 全书结束。
        handleChapterEnd()
    }

    /// 播放失败统一处理：先把诊断细节记进日志（HTTP 状态码、脱敏地址、
    /// 直链/转码、token 形态），最后给用户中文文案。
    private func handlePlaybackFailure(item: AVPlayerItem, error: Error?, interrupted: Bool) {
        let nsError = error as NSError?
        let event = item.errorLog()?.events.last
        let statusCode = event.flatMap { $0.errorStatusCode != 0 ? $0.errorStatusCode : nil }
        let notFound = ListenFailureDiagnostics.isNotFound(
            statusCode: statusCode,
            errorDomain: nsError?.domain ?? "",
            errorCode: nsError?.code ?? 0,
            description: error?.localizedDescription ?? "")
        let streamText = loadedStreamIndex.map { "流\($0 + 1)/\(streams.count)" } ?? "无流"
        let uriText = event?.uri.flatMap(URL.init(string:)).map(ListenFailureDiagnostics.sanitized)
            ?? loadedStreamIndex.flatMap { streams.indices.contains($0) ? ListenFailureDiagnostics.sanitized(streams[$0].url) : nil }
            ?? "无"
        diag("listen", "\(interrupted ? "播放中断" : "播放器加载失败") 《\(bookTitle)》 \(streamText) \(isTranscoded ? "转码" : "直链") HTTP=\(statusCode.map(String.init) ?? "-") 域=\(nsError?.domain ?? "-") 码=\(nsError?.code ?? 0) \(event?.errorComment ?? "") 地址=\(uriText) token=\(client?.streamTokenDescription ?? "-") 位置=\(Int(position))s", level: .error)

        if interrupted, !notFound {
            failMessage("音频读取中断，请重试")
        } else {
            failMessage(ListenFailureDiagnostics.userMessage(notFound: notFound, transcoded: isTranscoded))
        }
    }

    /// 字幕同步需要准确定位：直链 MP3 跳转靠估算，时长对得上也
    /// 可能偏几秒（Xing 索引粒度约 1%），时长核对查不出来。
    /// 有字幕的书直接切转码（HLS 按分片定位，落点准）并按书记住；
    /// 用户手动切回过直链的不再自动切。
    func setSubtitleAccuracyNeeded(_ needed: Bool) {
        guard needed, !isTranscoded, !isLocalFile,
              let loadedStreamIndex, streams.indices.contains(loadedStreamIndex)
        else { return }
        let stream = streams[loadedStreamIndex]
        if ListenChapterCache.isCacheable(duration: stream.duration) {
            statusMessage = "字幕定位：本章缓存中，好了自动切本地播放"
            diag("listen", "字幕已加载，缓存本章保证定位准确 《\(bookTitle)》", level: .warn)
            ensureCached(streamIndex: loadedStreamIndex)
        } else {
            statusMessage = "单文件太长无法缓存，字幕定位可能有偏差"
            diag("listen", "字幕已加载，但本流时长 \(Int(stream.duration))s 超过缓存上限 《\(bookTitle)》", level: .warn)
        }
    }

    // MARK: - 章节本地缓存

    private func cachedFileURL(for stream: ListenTrackStream) -> URL? {
        guard let bookId, let accountId else { return nil }
        return ListenChapterCache.playableFile(
            accountId: accountId, bookId: bookId,
            streamIndex: stream.index, sourceExtension: stream.fileExtension)
    }

    private func cacheKeepSet() -> Set<String> {
        guard let bookId, let accountId else { return [] }
        var keep: Set<String> = []
        for index in [loadedStreamIndex, loadedStreamIndex.map { $0 + 1 }] {
            if let index, streams.indices.contains(index) {
                let stream = streams[index]
                keep.insert(ListenChapterCache.fileName(
                    accountId: accountId, bookId: bookId,
                    streamIndex: stream.index,
                    fileExtension: stream.fileExtension))
                keep.insert(ListenChapterCache.fileName(
                    accountId: accountId, bookId: bookId,
                    streamIndex: stream.index,
                    fileExtension: ListenChapterCache.playableExtension(
                        sourceExtension: stream.fileExtension)))
            }
        }
        return keep
    }

    /// 后台把一条流的文件下到本地缓存；MP3 还要转封装成 M4A
    /// （AVPlayer 对 MP3 的 seek 靠索引估算，本地也偏；M4A 有
    /// 逐样本表，seek 精确）。备好且正在播这条流时在当前位置
    /// 无缝切过去。
    private func ensureCached(streamIndex: Int) {
        guard !isTranscoded, let bookId, let accountId, let client,
              streams.indices.contains(streamIndex),
              cacheTasks[streamIndex] == nil else { return }
        let stream = streams[streamIndex]
        guard ListenChapterCache.isCacheable(duration: stream.duration),
              cachedFileURL(for: stream) == nil else { return }
        let destination = ListenChapterCache.fileURL(
            accountId: accountId, bookId: bookId,
            streamIndex: stream.index, fileExtension: stream.fileExtension)
        let myEpoch = epoch
        diag("listen", "章节缓存开始 流\(streamIndex + 1)/\(streams.count)")
        cacheTasks[streamIndex] = Task { [weak self] in
            do {
                if ListenChapterCache.existingFile(
                    accountId: accountId, bookId: bookId,
                    streamIndex: stream.index,
                    fileExtension: stream.fileExtension) == nil {
                    let bytes = try await client.downloadStream(url: stream.url, to: destination)
                    diag("listen", "章节缓存完成 流\(streamIndex + 1) \(bytes / 1024)KB")
                }
                guard let self, self.epoch == myEpoch else { return }
                if stream.fileExtension == "mp3",
                   !ListenChapterCache.hasRemuxFailed(accountId: accountId, bookId: bookId,
                                                      streamIndex: stream.index) {
                    let m4aURL = ListenChapterCache.fileURL(
                        accountId: accountId, bookId: bookId,
                        streamIndex: stream.index, fileExtension: "m4a")
                    let remuxed = await ListenChapterCache.remuxToM4A(
                        source: destination, destination: m4aURL)
                    guard self.epoch == myEpoch else { return }
                    if remuxed {
                        try? FileManager.default.removeItem(at: destination)
                        diag("listen", "章节转封装完成 流\(streamIndex + 1)（M4A，seek 精确）")
                    } else {
                        ListenChapterCache.markRemuxFailed(
                            accountId: accountId, bookId: bookId, streamIndex: stream.index)
                        diag("listen", "章节转封装失败 流\(streamIndex + 1)，回退 MP3 本地播", level: .warn)
                    }
                }
                self.cacheTasks[streamIndex] = nil
                self.cacheRetryCounts[streamIndex] = nil
                ListenChapterCache.evictIfNeeded(keeping: self.cacheKeepSet())
                if self.loadedStreamIndex == streamIndex, !self.isLocalFile {
                    self.swapToLocalFile(streamIndex: streamIndex)
                }
                self.maybePrefetchNextStream()
            } catch {
                guard let self, self.epoch == myEpoch else { return }
                self.cacheTasks[streamIndex] = nil
                diag("listen", "章节缓存失败 流\(streamIndex + 1)：\(error.localizedDescription)", level: .warn)
                // 下载失败不重试的话整章都停在远程播、定位不准；
                // 网络抖动多半是一过性的，隔 10 秒自动重试一次
                let retries = self.cacheRetryCounts[streamIndex] ?? 0
                if retries < 1 {
                    self.cacheRetryCounts[streamIndex] = retries + 1
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(10))
                        guard let self, self.epoch == myEpoch else { return }
                        diag("listen", "章节缓存重试 流\(streamIndex + 1)")
                        self.ensureCached(streamIndex: streamIndex)
                    }
                }
            }
        }
    }

    /// 把当前远程 item 换成本地缓存文件，位置不变。
    private func swapToLocalFile(streamIndex: Int) {
        guard streams.indices.contains(streamIndex),
              let url = cachedFileURL(for: streams[streamIndex]) else { return }
        let stream = streams[streamIndex]
        // seek 还在飞时 position 可能还没更新到落点（tick 按
        // currentTime 写回），此时切换按 seek 目标落点，
        // 免得刚点的那行被切换丢掉
        let targetGlobal = (seekPendingSince != nil && lastSeekTargetGlobal >= 0)
            ? lastSeekTargetGlobal : position
        let itemTime = ListenChapterMath.itemTime(global: targetGlobal, trackStartOffset: stream.startOffset)
        let item = AVPlayerItem(url: url)
        attachItemObservers(item)
        player.replaceCurrentItem(with: item)
        loadedStreamIndex = streamIndex
        isLocalFile = true
        pendingGlobalStart = nil
        seekInternal(to: itemTime, thenPlay: wantsPlayback)
        diag("listen", "已切换本地缓存播放 流\(streamIndex + 1)")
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
        player.pause()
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

    /// 卡住诊断定时器（墙钟驱动）：周期时间观察者只在播放推进时
    /// 触发，起播前卡住时 tick 不跑；就绪后 seek 卡住时 item 已
    /// ready、旧诊断又直接返回。两种卡法都要靠这个定时器兜底。
    private func startStallDiagTimer() {
        stallDiagTimer?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.diagnoseStallIfNeeded() }
        }
        RunLoop.main.add(timer, forMode: .common)
        stallDiagTimer = timer
    }

    /// 播放器长时间没推进时把状态与错误日志摘出来写进运行日志：
    /// HLS 起播失败时状态可能一直停在 unknown（不失败、不卡住），
    /// 就绪后 seek 到未生成的分片也会一直等完成回调；两种情况
    /// 只有 errorLog 里有分片的 HTTP 状态（401 鉴权 / 404 分片
    /// 还没生成 / 超时），不摘出来无从下手。
    private func diagnoseStallIfNeeded() {
        guard let item = player.currentItem, item.status != .failed else {
            bufferingDiagSince = nil
            return
        }
        let waitingForReady = item.status != .readyToPlay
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
        guard let since = bufferingDiagSince,
              now.timeIntervalSince(since) > 8,
              let last = lastBufferingDiag,
              now.timeIntervalSince(last) > 8 else { return }
        lastBufferingDiag = now
        let event = item.errorLog()?.events.last
        let eventText = event.map {
            "HTTP=\($0.errorStatusCode) \($0.errorComment ?? "") 地址=\(ListenFailureDiagnostics.sanitized(URL(string: $0.uri ?? "") ?? URL(fileURLWithPath: "/")))"
        } ?? "无错误事件"
        let seekableEnd = item.seekableTimeRanges.last.map {
            Self.safeIntSeconds(CMTimeRangeGetEnd($0.timeRangeValue).seconds)
        } ?? -1
        let phase = waitingForSeek ? "等待seek完成" : "等待起播"
        diag("listen",
             "\(phase) \(Int(now.timeIntervalSince(since)))s \(isTranscoded ? "转码" : "直链") 状态=\(item.status.rawValue) 播放控制=\(player.timeControlStatus.rawValue) 当前=\(Self.safeIntSeconds(player.currentTime().seconds))s 可seek到=\(seekableEnd)s 已载区间=\(item.loadedTimeRanges.count) \(eventText)",
             level: .warn)
        recoverTranscodeStallIfNeeded(item: item, waitingSince: since, now: now)
    }

    /// 转码 seek 卡住自愈：目标段还没生成时服务器先重置转码到
    /// 目标附近、当次请求回 404，播放器对 404 分片的重试不一定
    /// 能等到分片生成。卡住超 20 秒就重建 item 再 seek 一次——
    /// 此时服务器已在目标附近生成，重拉大概率直接命中。
    /// 每会话最多 3 次，超了就停在诊断日志上等人工看。
    private func recoverTranscodeStallIfNeeded(item: AVPlayerItem, waitingSince: Date, now: Date) {
        guard isTranscoded, seekPendingSince != nil,
              now.timeIntervalSince(waitingSince) > 20,
              transcodeStallRetries < 3,
              let loadedStreamIndex, streams.indices.contains(loadedStreamIndex)
        else { return }
        transcodeStallRetries += 1
        diag("listen", "转码seek卡住，重建播放重试 第\(transcodeStallRetries)次 目标=\(Int(position))s", level: .warn)
        bufferingDiagSince = nil
        seekPendingSince = nil
        let stream = streams[loadedStreamIndex]
        let newItem = makeItem(url: stream.url)
        attachItemObservers(newItem)
        player.replaceCurrentItem(with: newItem)
        seekInternal(
            to: ListenChapterMath.itemTime(global: position, trackStartOffset: stream.startOffset),
            thenPlay: wantsPlayback)
    }

    private func tick() {
        sleepRemaining = sleepPolicy.remaining
        sleepWaitingForEnd = sleepPolicy.waitingForEnd
        diagnoseStallIfNeeded()
        guard let item = player.currentItem, item.status == .readyToPlay,
              let loadedStreamIndex, streams.indices.contains(loadedStreamIndex)
        else { return }
        let itemSeconds = player.currentTime().seconds
        guard itemSeconds.isFinite, itemSeconds >= 0 else { return }
        let stream = streams[loadedStreamIndex]
        let global = ListenChapterMath.globalTime(itemTime: itemSeconds,
                                                  trackStartOffset: stream.startOffset)
        position = min(global, duration > 0 ? duration : global)
        refreshEffectiveSpeed()
        if isPlaying, abs(Double(player.rate) - effectiveSpeed) > 0.001 {
            player.rate = Float(effectiveSpeed)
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
        guard !interrupted, player.currentItem?.status == .readyToPlay,
              pendingGlobalStart == nil else { return }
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
        player.playImmediately(atRate: Float(effectiveSpeed))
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
            player.pause()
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
        player.pause()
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
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        seekGeneration += 1
        let generation = seekGeneration
        seekPendingSince = Date()
        diag("listen", "seek 开始 目标=\(Int(seconds))s \(isTranscoded ? "转码" : "直链")")
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) {
            [weak self] finished in
            DispatchQueue.main.async {
                guard let self else { return }
                MainActor.assumeIsolated {
                    guard self.seekGeneration == generation else { return }
                    self.seekPendingSince = nil
                    // 落点偏差诊断：远程流 seek 偶有估算误差，
                    // 偏差大时记日志区分是落点问题还是字幕时间轴问题；
                    // finished=false 说明 seek 被打断/没真正落点
                    let landed = self.player.currentTime().seconds
                    if finished { self.transcodeStallRetries = 0 }
                    diag("listen", "seek 完成=\(finished) 目标=\(String(format: "%.1f", seconds))s 实际=\(landed.isFinite ? String(format: "%.1f", landed) : "-1")s \(self.isLocalFile ? "本地" : (self.isTranscoded ? "转码" : "直链"))",
                         level: finished && landed.isFinite && abs(landed - seconds) <= 1.5 ? .info : .warn)
                    if thenPlay, self.wantsPlayback {
                        self.activateSessionAndPlay()
                    }
                }
            }
        }
    }

    private func syncPlayState() {
        switch player.timeControlStatus {
        case .playing:
            isPlaying = true
            isBuffering = false
            if state == .loading || state == .paused { state = .playing }
        case .waitingToPlayAtSpecifiedRate:
            isBuffering = true
            isPlaying = false
        case .paused:
            isPlaying = false
            // XMGO 真机守卫：换 item 途中的瞬态 .paused 不能清掉
            // 加载中的缓冲标记，否则播放图标会闪。
            if state != .loading || !wantsPlayback { isBuffering = false }
            if state == .playing || state == .loading { state = .paused }
        @unknown default:
            break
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
        player.pause()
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
