import Foundation

/// 播放进度上报的接缝（XMGO 的 ProgressSink 模式）：引擎只管报事件，
/// ABS 的心跳/PATCH/关会话细节都在实现里。
protocol ListenProgressSink: AnyObject {
    func playbackStarted(bookId: String, position: TimeInterval)
    func playbackProgress(bookId: String, position: TimeInterval, duration: TimeInterval)
    func playbackPaused(bookId: String, position: TimeInterval, duration: TimeInterval)
    func playbackFinished(bookId: String, duration: TimeInterval)
    /// 切书/停播：关掉当前会话（转码文件靠 close 清理，不关会堆垃圾）
    func playbackEnded(bookId: String, position: TimeInterval, duration: TimeInterval)
}

/// ABS 进度同步：播放中每 15 秒心跳 sync（引擎的 tick 已按 15 秒节流），
/// 暂停/结束 PATCH 兜底。session 失效（404，被别的设备顶掉或服务器重启）
/// 后静默改走 PATCH，不重试 sync、不打扰播放。
final class ABSProgressSink: ListenProgressSink {
    private var client: ABSClient?
    private var sessionId: String?
    private var sessionAlive = false
    private var lastSyncAt = Date.distantPast
    private var listenedSinceSync: TimeInterval = 0
    private var lastReportedPosition: TimeInterval = 0

    /// 新会话建立时由引擎调用（play 响应回来后）。
    func attach(client: ABSClient, sessionId: String) {
        self.client = client
        self.sessionId = sessionId
        sessionAlive = true
        lastSyncAt = Date()
        listenedSinceSync = 0
    }

    func playbackStarted(bookId: String, position: TimeInterval) {
        lastReportedPosition = position
        lastSyncAt = Date()
        listenedSinceSync = 0
    }

    func playbackProgress(bookId: String, position: TimeInterval, duration: TimeInterval) {
        // timeListened 按位置推进量估（倍速下推进更快，服务器统计口径一致）
        let advanced = position - lastReportedPosition
        if advanced > 0, advanced < 120 { listenedSinceSync += advanced }
        lastReportedPosition = position

        guard let client else { return }
        let listened = listenedSinceSync
        listenedSinceSync = 0
        lastSyncAt = Date()
        if sessionAlive, let sessionId {
            Task { [weak self] in
                do {
                    try await client.sync(sessionId: sessionId, currentTime: position,
                                          timeListened: listened, duration: duration)
                } catch ABSClient.ABSError.sessionExpired {
                    self?.sessionAlive = false
                    try? await client.patchProgress(itemId: bookId, currentTime: position,
                                                    duration: duration)
                } catch {
                    // 心跳失败不打扰播放：下一次心跳或暂停 PATCH 会补上
                }
            }
        } else {
            Task {
                try? await client.patchProgress(itemId: bookId, currentTime: position,
                                                duration: duration)
            }
        }
    }

    func playbackPaused(bookId: String, position: TimeInterval, duration: TimeInterval) {
        lastReportedPosition = position
        guard let client else { return }
        Task {
            try? await client.patchProgress(itemId: bookId, currentTime: position,
                                            duration: duration)
        }
    }

    func playbackFinished(bookId: String, duration: TimeInterval) {
        guard let client else { return }
        let sessionId = self.sessionId
        let alive = sessionAlive
        sessionAlive = false
        self.sessionId = nil
        Task {
            try? await client.markFinished(itemId: bookId, duration: duration)
            if alive, let sessionId {
                try? await client.closeSession(sessionId: sessionId, currentTime: duration,
                                               timeListened: 0, duration: duration)
            }
        }
    }

    func playbackEnded(bookId: String, position: TimeInterval, duration: TimeInterval) {
        guard let client else { return }
        let sessionId = self.sessionId
        let alive = sessionAlive
        sessionAlive = false
        self.sessionId = nil
        let listened = listenedSinceSync
        listenedSinceSync = 0
        Task {
            if alive, let sessionId {
                do {
                    try await client.closeSession(sessionId: sessionId, currentTime: position,
                                                  timeListened: listened, duration: duration)
                    return
                } catch {
                    // close 失败也走 PATCH 兜底，进度不能丢
                }
            }
            try? await client.patchProgress(itemId: bookId, currentTime: position,
                                            duration: duration)
        }
    }
}
