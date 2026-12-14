import Foundation
import MediaPlayer
import UIKit

/// 锁屏 / 耳机媒体集成：XMGO 的 NowPlayingController 原样移植，
/// 数据源从 Track 换成「书 + 当前章」。封面缓存的坑（系统快照丢图后
/// 读回 nil 导致封面永久消失）保留 XMGO 的修法：只信自己缓存的那份。
final class ListenNowPlayingController {
    var onPlay: (@MainActor () -> Void)?
    var onPause: (@MainActor () -> Void)?
    var onTogglePlayPause: (@MainActor () -> Void)?
    var onNextChapter: (@MainActor () -> Void)?
    var onPreviousChapter: (@MainActor () -> Void)?
    var onSeek: (@MainActor (TimeInterval) -> Void)?
    var onRateChange: (@MainActor (Double) -> Void)?
    var onSkip: (@MainActor (TimeInterval) -> Void)?

    private let infoCenter = MPNowPlayingInfoCenter.default()
    private let commandCenter = MPRemoteCommandCenter.shared()
    private var configured = false
    private var artworkBookId: String?
    private var cachedArtwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?

    func configure() {
        guard !configured else { return }
        configured = true

        commandCenter.playCommand.addTarget { [weak self] _ in
            self?.dispatch { $0.onPlay?() }
            return .success
        }
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            self?.dispatch { $0.onPause?() }
            return .success
        }
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.dispatch { $0.onTogglePlayPause?() }
            return .success
        }
        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            self?.dispatch { $0.onNextChapter?() }
            return .success
        }
        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            self?.dispatch { $0.onPreviousChapter?() }
            return .success
        }
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let position = event.positionTime
            self?.dispatch { $0.onSeek?(position) }
            return .success
        }
        // 有声书锁屏要 ±15/30 秒：耳机双击/三击常映射到 skip 命令
        commandCenter.skipForwardCommand.preferredIntervals = [15, 30]
        commandCenter.skipBackwardCommand.preferredIntervals = [15, 30]
        commandCenter.skipForwardCommand.addTarget { [weak self] event in
            guard let event = event as? MPSkipIntervalCommandEvent else {
                return .commandFailed
            }
            let interval = event.interval
            self?.dispatch { $0.onSkip?(interval) }
            return .success
        }
        commandCenter.skipBackwardCommand.addTarget { [weak self] event in
            guard let event = event as? MPSkipIntervalCommandEvent else {
                return .commandFailed
            }
            let interval = event.interval
            self?.dispatch { $0.onSkip?(-interval) }
            return .success
        }
        commandCenter.changePlaybackRateCommand.supportedPlaybackRates =
            [0.5, 0.75, 1, 1.25, 1.5, 2, 3] as [NSNumber]
        commandCenter.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else {
                return .commandFailed
            }
            let rate = Double(event.playbackRate)
            self?.dispatch { $0.onRateChange?(rate) }
            return .success
        }
    }

    private func dispatch(_ body: @MainActor (ListenNowPlayingController) -> Void) {
        MainActor.assumeIsolated { body(self) }
    }

    func update(bookId: String?, bookTitle: String, author: String,
                chapterTitle: String, coverURL: URL?,
                isPlaying: Bool, rate: Double,
                position: TimeInterval, duration: TimeInterval,
                canNext: Bool, canPrevious: Bool) {
        commandCenter.nextTrackCommand.isEnabled = canNext
        commandCenter.previousTrackCommand.isEnabled = canPrevious
        commandCenter.changePlaybackRateCommand.isEnabled = bookId != nil
        commandCenter.skipForwardCommand.isEnabled = bookId != nil
        commandCenter.skipBackwardCommand.isEnabled = bookId != nil

        guard let bookId else {
            clear()
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: chapterTitle,
            MPMediaItemPropertyArtist: author,
            MPMediaItemPropertyAlbumTitle: bookTitle,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, position),
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyMediaType:
                MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if artworkBookId == bookId, let cachedArtwork {
            info[MPMediaItemPropertyArtwork] = cachedArtwork
        }
        infoCenter.nowPlayingInfo = info
        infoCenter.playbackState = isPlaying ? .playing : .paused
        if artworkBookId != bookId {
            loadArtwork(bookId: bookId, url: coverURL)
        }
    }

    func clear() {
        artworkTask?.cancel()
        artworkBookId = nil
        cachedArtwork = nil
        infoCenter.nowPlayingInfo = nil
        infoCenter.playbackState = .stopped
        commandCenter.nextTrackCommand.isEnabled = false
        commandCenter.previousTrackCommand.isEnabled = false
        commandCenter.changePlaybackRateCommand.isEnabled = false
        commandCenter.skipForwardCommand.isEnabled = false
        commandCenter.skipBackwardCommand.isEnabled = false
    }

    private func loadArtwork(bookId: String, url: URL?) {
        artworkTask?.cancel()
        artworkBookId = bookId
        cachedArtwork = nil
        guard let url else { return }
        artworkTask = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = UIImage(data: data) else { return }
            let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            await MainActor.run { [weak self] in
                guard let self, self.artworkBookId == bookId else { return }
                self.cachedArtwork = artwork
                guard var info = self.infoCenter.nowPlayingInfo else { return }
                info[MPMediaItemPropertyArtwork] = artwork
                self.infoCenter.nowPlayingInfo = info
            }
        }
    }
}
