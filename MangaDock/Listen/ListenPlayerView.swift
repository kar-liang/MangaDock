import AVFoundation
import AVKit
import MediaPlayer
import SwiftUI

/// 听书播放页 + 迷你条：XMGO PlayerView 原样移植（Yuan 2026-12-14 定
/// UI 用 XMGO 的），只换数据源——队列变章节表、音质徽标变章节徽标、
/// 评论位换定时关闭、传输区加 ±15 秒（有声书刚需，XMGO 曾按用户
/// 决定去掉，听书场景加回来）。布局数值、封面呼吸、队列形变、
/// 音量条真机修复全部保留 XMGO 的实现。

/// 液态玻璃的可用性兜底：MangaDock 部署目标 iOS 18，glassEffect 是
/// iOS 26 的 API，老系统退回 ultraThinMaterial（和 Components.swift
/// 的 glassPanel 同一口径）。
extension View {
    @ViewBuilder
    func listenGlassDisc() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Circle())
        } else {
            self.background(.ultraThinMaterial, in: Circle())
        }
    }

    @ViewBuilder
    func listenGlassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
        }
    }
}

func formatListenTime(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded())
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%d:%02d", minutes, secs)
}

// MARK: - 迷你条

struct ListenMiniPlayerView: View {
    @Environment(ListenPlayerEngine.self) private var engine
    var onOpen: () -> Void
    let artworkTransitionID: String
    let artworkTransitionNamespace: Namespace.ID

    var body: some View {
        if engine.hasBook {
            HStack(spacing: 12) {
                ListenCoverImage(accountId: engine.currentAccountId ?? "",
                                 bookId: engine.bookId ?? "",
                                 url: engine.coverURL, cornerRadius: 7)
                    .frame(width: 40, height: 40)
                    .matchedTransitionSource(
                        id: artworkTransitionID,
                        in: artworkTransitionNamespace)
                VStack(alignment: .leading, spacing: 2) {
                    Text(engine.currentChapter?.title ?? engine.bookTitle)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(engine.bookTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let message = engine.errorMessage {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel(message)
                }
                Button {
                    engine.togglePlayPause()
                } label: {
                    ListenPlayPauseLabel(isPlaying: engine.isPlaying, glyphSize: 20)
                }
                .buttonStyle(.plain)
                Button {
                    engine.nextChapter()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.body)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }
        }
    }
}

/// 播放/暂停图标：XMGO 真机结论用 symbol replace，不用自绘形变。
struct ListenPlayPauseLabel: View {
    var isPlaying: Bool
    var glyphSize: CGFloat

    var body: some View {
        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
            .font(.system(size: glyphSize))
            .contentTransition(.symbolEffect(
                .replace.downUp.wholeSymbol,
                options: .speed(1.6)))
            .animation(.snappy(duration: 0.2, extraBounce: 0),
                       value: isPlaying)
            .frame(width: glyphSize, height: glyphSize)
    }
}

// MARK: - 氛围背景

@MainActor
@Observable
final class ListenCoverColorExtractor {
    private(set) var color: Color = ListenCoverColorExtractor.fallback

    @ObservationIgnored private var currentKey: String?
    @ObservationIgnored private static var cache: [String: Color] = [:]

    static let fallback = Color(red: 0.15, green: 0.15, blue: 0.17)

    func update(accountId: String, bookId: String?, url: URL?) {
        guard let bookId, url != nil else {
            currentKey = nil
            color = Self.fallback
            return
        }
        if bookId == currentKey { return }
        currentKey = bookId
        if let cached = Self.cache[bookId] {
            color = cached
            return
        }
        Task { [weak self] in
            guard let image = await ListenCoverCache.shared.image(
                accountId: accountId, bookId: bookId, url: url),
                  let extracted = Self.extract(from: image) else { return }
            guard let self, self.currentKey == bookId else { return }
            Self.cache[bookId] = extracted
            self.color = extracted
        }
    }

    private static func extract(from image: UIImage) -> Color? {
        guard let cgImage = image.cgImage else { return nil }
        var pixel: [UInt8] = [0, 0, 0, 255]
        let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { return nil }
        return Color(red: Double(pixel[0]) / 255 * 0.8,
                     green: Double(pixel[1]) / 255 * 0.8,
                     blue: Double(pixel[2]) / 255 * 0.8)
    }
}

private struct ListenAmbientBackground: View {
    let color: Color
    let seed: String

    var body: some View {
        ZStack {
            Color.black
            LinearGradient(
                colors: [color, color.opacity(0.5), Color.black.opacity(0.94)],
                startPoint: .top, endPoint: .bottom)
                .id(seed)
                .transition(.opacity)
        }
        .animation(.easeInOut(duration: 0.8), value: seed)
        .ignoresSafeArea()
    }
}

// MARK: - 系统音量（XMGO 自定义滑杆原样带，含弹回修复）

private enum ListenVolumeSliderArtwork {
    static let thumb: UIImage = {
        let size = CGSize(width: 44, height: 26)
        return UIGraphicsImageRenderer(size: size).image { _ in
            UIColor.white.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size),
                         cornerRadius: size.height / 2).fill()
        }
    }()

    static let minimumTrack: UIImage = trackImage(color: .white)
    static let maximumTrack: UIImage =
        trackImage(color: UIColor.white.withAlphaComponent(0.3))

    private static func trackImage(color: UIColor) -> UIImage {
        let size = CGSize(width: 12, height: 5)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size),
                         cornerRadius: size.height / 2).fill()
        }
        return image.resizableImage(
            withCapInsets: UIEdgeInsets(top: 0, left: 3, bottom: 0, right: 3),
            resizingMode: .stretch)
    }
}

private final class ListenSystemVolumeSliderView: UIView {
    private let slider = UISlider()
    private let routeView = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private var volumeObservation: NSKeyValueObservation?
    private var isDragging = false
    weak var engine: ListenPlayerEngine?
    private var lastWrittenVolume: Float?
    private var settleUntil: Date?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        routeView.alpha = 0.01
        routeView.showsRouteButton = false
        addSubview(routeView)

        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.setThumbImage(ListenVolumeSliderArtwork.thumb, for: .normal)
        slider.setMinimumTrackImage(ListenVolumeSliderArtwork.minimumTrack, for: .normal)
        slider.setMaximumTrackImage(ListenVolumeSliderArtwork.maximumTrack, for: .normal)
        slider.addTarget(self, action: #selector(sliderValueChanged),
                         for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderDragBegan),
                         for: .touchDown)
        slider.addTarget(self, action: #selector(sliderDragEnded),
                         for: [.touchUpInside, .touchUpOutside, .touchCancel])
        addSubview(slider)

        slider.value = AVAudioSession.sharedInstance().outputVolume
        volumeObservation = AVAudioSession.sharedInstance().observe(
            \.outputVolume, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.syncFromSystem() }
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { volumeObservation?.invalidate() }

    override func layoutSubviews() {
        super.layoutSubviews()
        slider.frame = bounds
        routeView.frame = bounds
    }

    private func syncFromSystem() {
        guard !isDragging else { return }
        let value = AVAudioSession.sharedInstance().outputVolume
        if let last = lastWrittenVolume {
            if abs(value - last) > 0.02 {
                if let until = settleUntil, Date() < until { return }
                lastWrittenVolume = nil
                settleUntil = nil
            } else {
                lastWrittenVolume = nil
                settleUntil = nil
            }
        }
        if abs(slider.value - value) > 0.001 { slider.value = value }
    }

    @objc private func sliderValueChanged() {
        engine?.activateSessionForVolume()
        lastWrittenVolume = slider.value
        setSystemVolume(slider.value)
    }

    @objc private func sliderDragBegan() {
        engine?.activateSessionForVolume()
        isDragging = true
    }

    @objc private func sliderDragEnded() {
        isDragging = false
        settleUntil = Date().addingTimeInterval(1.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.syncFromSystem()
        }
    }

    private func setSystemVolume(_ value: Float) {
        guard let systemSlider = routeView.subviews
            .compactMap({ $0 as? UISlider }).first else { return }
        systemSlider.value = value
        systemSlider.sendActions(for: .valueChanged)
    }
}

private struct ListenSystemVolumeSlider: UIViewRepresentable {
    let engine: ListenPlayerEngine

    func makeUIView(context: Context) -> ListenSystemVolumeSliderView {
        let view = ListenSystemVolumeSliderView(frame: .zero)
        view.engine = engine
        return view
    }

    func updateUIView(_ uiView: ListenSystemVolumeSliderView, context: Context) {}
}

private struct ListenAirPlayRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .white
        view.backgroundColor = .clear
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - 全屏播放页

/// 播放页的飞行封面：独立成 Equatable 子视图，引擎每秒数次的进度
/// 刷新不会重跑它的 body，缩放动画不被打断。阴影在 scaleEffect
/// 之前，栅格化一次后随图面变换；两条动画分别由 isPlaying 与
/// minimized 触发（后者排在外层，两者同帧变化时以小图 morph 为准）。
private struct ListenFlyingCover: View, Equatable {
    let accountId: String
    let bookId: String
    let coverURL: URL?
    let side: CGFloat
    let scale: CGFloat
    let center: CGPoint
    let isPlaying: Bool
    /// 章节列表或字幕模式下封面缩到左上角小图
    let minimized: Bool

    var body: some View {
        ListenCoverImage(accountId: accountId, bookId: bookId,
                         url: coverURL, cornerRadius: 12)
            .frame(width: side, height: side)
            .shadow(color: .black.opacity(0.32), radius: 24, x: 0, y: 14)
            .scaleEffect(scale)
            .position(x: center.x, y: center.y)
            .animation(isPlaying
                       ? .spring(response: 0.42, dampingFraction: 0.78)
                       : .spring(response: 0.45, dampingFraction: 0.9),
                       value: isPlaying)
            .animation(.smooth(duration: 0.30), value: minimized)
            .allowsHitTesting(false)
    }
}

struct ListenPlayerView: View {
    @Environment(ListenPlayerEngine.self) private var engine
    @Environment(ListenPlaybackSettingsStore.self) private var settingsStore
    @Environment(\.dismiss) private var dismiss
    let artworkTransitionID: String
    let artworkTransitionNamespace: Namespace.ID

    @State private var panel: Panel?
    @State private var showChapters = false
    @State private var showLyrics = false
    @State private var bigFullFrame = CGRect.zero
    @State private var thumbFrame = CGRect.zero
    @State private var scrubbing = false
    @State private var scrubPosition: Double = 0
    @State private var extractor = ListenCoverColorExtractor()
    @StateObject private var lyricsLoader = ListenLyricsLoader()
    @State private var lyricOffset: Double = 0
    @State private var controlsVisible = true
    @State private var controlsHideTask: Task<Void, Never>?

    /// 封面缩到左上角小图的模式：章节列表或字幕（Apple Music 式）
    private var coverMinimized: Bool { showChapters || showLyrics }

    private enum Panel: String, Identifiable {
        case speed, sleep
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            pageContent
                .sheet(item: $panel) { panel in
                    switch panel {
                    case .speed: ListenSpeedPanel()
                    case .sleep: ListenSleepPanel()
                    }
                }
                .task(id: showLyrics
                      ? "\(engine.bookId ?? "")|\(engine.currentTrackIndex)"
                      : "off") {
                    guard showLyrics, let bookId = engine.bookId,
                          let accountId = engine.currentAccountId else { return }
                    lyricOffset = ListenLyricsOffsetStore.offset(
                        bookId: bookId, trackIndex: engine.currentTrackIndex)
                    await lyricsLoader.load(
                        bookId: bookId, accountId: accountId,
                        trackIndex: engine.currentTrackIndex,
                        trackStartOffset: engine.currentTrackStartOffset)
                    if lyricsLoader.lyrics != nil {
                        engine.setSubtitleAccuracyNeeded(true)
                    }
                }
                .onChange(of: showLyrics) { _, open in
                    if open {
                        pokeControls()
                    } else {
                        controlsHideTask?.cancel()
                        controlsVisible = true
                    }
                }
                .onChange(of: engine.isPlaying) { _, playing in
                    if playing {
                        scheduleControlsHide()
                    } else {
                        controlsHideTask?.cancel()
                        controlsVisible = true
                    }
                }
                .onChange(of: engine.errorMessage) { _, message in
                    if message != nil { pokeControls() }
                }
                .onAppear {
                    extractor.update(accountId: engine.currentAccountId ?? "",
                                     bookId: engine.bookId, url: engine.coverURL)
                }
                .onChange(of: engine.bookId) { _, _ in
                    scrubbing = false
                    extractor.update(accountId: engine.currentAccountId ?? "",
                                     bookId: engine.bookId, url: engine.coverURL)
                }
                .onDisappear {
                    controlsHideTask?.cancel()
                    engine.deactivateSessionIfPaused()
                }
        }
    }

    /// 字幕模式下控制区 4 秒无交互自动淡出（Apple Music 式），
    /// 点字幕区任意处唤回；暂停时不隐藏，免得找不到播放键
    private func pokeControls() {
        controlsVisible = true
        scheduleControlsHide()
    }

    private var lyricOffsetLabel: String {
        if lyricOffset > 0 {
            return "延后 \(String(format: "%.1f", lyricOffset)) 秒"
        }
        return "提前 \(String(format: "%.1f", -lyricOffset)) 秒"
    }

    private func adjustLyricOffset(by delta: Double) {
        adjustLyricOffset(to: lyricOffset + delta)
    }

    private func adjustLyricOffset(to value: Double) {
        lyricOffset = min(max(value, -30), 30)
        if let bookId = engine.bookId {
            ListenLyricsOffsetStore.setOffset(
                lyricOffset, bookId: bookId,
                trackIndex: engine.currentTrackIndex)
        }
        pokeControls()
    }

    private func scheduleControlsHide() {
        controlsHideTask?.cancel()
        guard showLyrics else { return }
        controlsHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, showLyrics, engine.isPlaying else { return }
            controlsVisible = false
        }
    }

    private var pageContent: some View {
        ZStack {
            ListenAmbientBackground(
                color: extractor.color,
                seed: engine.bookId ?? "none")
            if engine.hasBook {
                playerPage
            } else {
                emptyState
            }
        }
    }

    private enum Layout {
        static let horizontalPadding: CGFloat = 32
        static let grabberHeight: CGFloat = 34
        static let topInset: CGFloat = 10
        static let coreHeight: CGFloat = 279
        static let bottomPadding: CGFloat = 3
        static let progressHeight: CGFloat = 52
        static let progressToTransport: CGFloat = 19
        static let transportHeight: CGFloat = 82
        static let transportToVolume: CGFloat = 31
        static let volumeHeight: CGFloat = 42
        static let volumeToBottom: CGFloat = 3
        static let bottomRowHeight: CGFloat = 50
    }

    private static let coverZoneSpace = "listenCoverZone"
    private static let queueMorphAnimation =
        Animation.smooth(duration: 0.30)
    private static let queueListEntrance =
        Animation.timingCurve(0.42, 0, 0.58, 1, duration: 0.30)
            .delay(0.10)
    private static let queueListExit =
        Animation.timingCurve(0.42, 0, 0.58, 1, duration: 0.30)

    private static func frameChanged(_ old: CGRect, _ new: CGRect) -> Bool {
        guard new.width.isFinite, new.height.isFinite,
              new.minX.isFinite, new.minY.isFinite,
              new.width > 0, new.height > 0 else { return false }
        let tolerance: CGFloat = 0.5
        return abs(old.minX - new.minX) > tolerance
            || abs(old.minY - new.minY) > tolerance
            || abs(old.width - new.width) > tolerance
            || abs(old.height - new.height) > tolerance
    }

    private var playerPage: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let contentWidth = width - Layout.horizontalPadding * 2
            let zoneHeight = max(0, height - Layout.topInset
                                 - Layout.grabberHeight
                                 - Layout.coreHeight - Layout.bottomPadding)
            let side = coverSide(contentWidth: contentWidth,
                                 height: height, zoneHeight: zoneHeight)
            // 字幕模式控制区隐藏后，封面区向下扩展占满控制区的位置，
            // 字幕铺满全屏；封面尺寸仍按未扩展的区高算，飞行动画不受影响
            let controlsCollapsed = showLyrics && !controlsVisible
            let effectiveZoneHeight = controlsCollapsed
                ? zoneHeight + Layout.coreHeight : zoneHeight
            VStack(spacing: 0) {
                dragHandle
                coverZone(height: effectiveZoneHeight, side: side,
                          width: contentWidth)
                controlBlock
                    .frame(height: controlsCollapsed ? 0 : Layout.coreHeight)
                    .clipped()
            }
            .padding(.horizontal, Layout.horizontalPadding)
            .padding(.top, Layout.topInset)
            .frame(width: width, height: height, alignment: .top)
            .animation(.easeInOut(duration: 0.35), value: controlsVisible)
            .animation(.easeInOut(duration: 0.35), value: showLyrics)
        }
    }

    private func coverSide(contentWidth: CGFloat, height: CGFloat,
                           zoneHeight: CGFloat) -> CGFloat {
        let byWidth = contentWidth + 16
        let byHeight = height - Layout.coreHeight - 92
        let byZone = zoneHeight - 92
        return max(120, min(byWidth, byHeight, byZone))
    }

    private var dragHandle: some View {
        Capsule()
            .fill(Color.white.opacity(0.35))
            .frame(width: 60, height: 5)
            .padding(.top, 8)
            .frame(maxWidth: .infinity, minHeight: Layout.grabberHeight,
                   alignment: .top)
            .contentShape(Rectangle())
            .onTapGesture { dismiss() }
            .accessibilityLabel("收起播放器")
            .accessibilityAction { dismiss() }
    }

    private func coverZone(height: CGFloat, side: CGFloat,
                           width: CGFloat) -> some View {
        VStack(spacing: 0) {
            ZStack {
                VStack(spacing: 0) {
                    Spacer(minLength: 8)
                    Color.clear
                        .frame(width: side, height: side)
                        .onGeometryChange(for: CGRect.self, of: { proxy in
                            proxy.frame(in: .named(Self.coverZoneSpace))
                        }) { frame in
                            if Self.frameChanged(bigFullFrame, frame) {
                                bigFullFrame = frame
                            }
                        }
                    Spacer(minLength: 22)
                }
                chapterList
                    .opacity(showChapters ? 1 : 0)
                    .animation(showChapters ? Self.queueListEntrance
                                            : Self.queueListExit,
                               value: showChapters)
                    .allowsHitTesting(showChapters)
                    .accessibilityHidden(!showChapters)
                lyricsLayer
                    .opacity(showLyrics ? 1 : 0)
                    .animation(showLyrics ? Self.queueListEntrance
                                          : Self.queueListExit,
                               value: showLyrics)
                    .allowsHitTesting(showLyrics)
                    .accessibilityHidden(!showLyrics)
                flyingCover(zoneWidth: width, zoneHeight: height, side: side)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: Self.coverZoneSpace)
            .simultaneousGesture(TapGesture().onEnded { pokeControls() })
            // 字幕模式标题已在头部小图旁，底部标题行让位给字幕区
            if !showLyrics {
                titleRow
            }
        }
        .frame(height: height)
        .animation(.smooth(duration: 0.3), value: showLyrics)
    }

    /// 字幕层：头部与章节列表同口径（72pt 小图占位量 thumbFrame，
    /// 封面飞过来正好落位），下方字幕列表占满封面区
    private var lyricsLayer: some View {
        VStack(spacing: 0) {
            lyricsHeader
            ListenLyricsListView(loader: lyricsLoader, offset: lyricOffset) {
                pokeControls()
            }
        }
    }

    private var lyricsHeader: some View {
        HStack(spacing: 12) {
            thumbPlaceholder
            VStack(alignment: .leading, spacing: 2) {
                Text(engine.bookTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(engine.currentChapter?.title ?? engine.author)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer()
            overflowMenu
        }
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    /// 章节/字幕头部共用的封面落点占位：量出 thumbFrame 供飞行封面定位
    private var thumbPlaceholder: some View {
        Color.clear
            .frame(width: 72, height: 72)
            .onGeometryChange(for: CGRect.self, of: { proxy in
                proxy.frame(in: .named(Self.coverZoneSpace))
            }) { frame in
                if Self.frameChanged(thumbFrame, frame) {
                    thumbFrame = frame
                }
            }
    }

    private var controlBlock: some View {
        VStack(spacing: 0) {
            ListenProgressSectionView(scrubbing: $scrubbing,
                                      scrubPosition: $scrubPosition)
                .frame(height: Layout.progressHeight)
            Color.clear.frame(height: Layout.progressToTransport)
            transportSection
                .frame(height: Layout.transportHeight)
            Color.clear.frame(height: Layout.transportToVolume)
            volumeRow
                .frame(height: Layout.volumeHeight)
            Color.clear.frame(height: Layout.volumeToBottom)
            bottomBar
                .frame(height: Layout.bottomRowHeight)
        }
        .padding(.bottom, Layout.bottomPadding)
        .opacity(controlsVisible ? 1 : 0)
        .allowsHitTesting(controlsVisible)
        .animation(.easeInOut(duration: 0.35), value: controlsVisible)
        .overlay(alignment: .top) {
            if engine.errorMessage != nil || engine.statusMessage != nil {
                statusArea
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.45), in: Capsule())
                    .offset(y: -42)
            }
        }
    }

    /// 封面缩放只走 scaleEffect（固定尺寸图面），不动画 frame：
    /// 改 frame 会让图片每帧重新排版采样（Yuan 2026-12-14 录屏反馈）。
    /// 目标缩放直接由 isPlaying / coverMinimized 在同一次渲染里推导，
    /// 不再经 onChange 写状态——旧写法状态写入与动画触发不在同一事务，
    /// 时而动画时而直接跳变（3.11 真机反馈「有时候放大不顺、
    /// 有时候缩小不顺」）。阴影固定在缩放之前，栅格化一次后随图面
    /// 一起变换，不再逐帧重算大半径模糊。
    private func flyingCover(zoneWidth: CGFloat, zoneHeight: CGFloat,
                             side: CGFloat) -> some View {
        let thumbScale = (thumbFrame.width > 0 ? thumbFrame.width : 72) / side
        let scale = coverMinimized ? thumbScale : (engine.isPlaying ? 1 : 0.74)
        let center: CGPoint = {
            if coverMinimized {
                return thumbFrame.width > 0
                    ? CGPoint(x: thumbFrame.midX, y: thumbFrame.midY)
                    : CGPoint(x: 36, y: 48)
            }
            return bigFullFrame.width > 0
                ? CGPoint(x: bigFullFrame.midX, y: bigFullFrame.midY)
                : CGPoint(x: zoneWidth / 2, y: zoneHeight / 2)
        }()
        return ListenFlyingCover(
            accountId: engine.currentAccountId ?? "",
            bookId: engine.bookId ?? "",
            coverURL: engine.coverURL,
            side: side,
            scale: scale,
            center: center,
            isPlaying: engine.isPlaying,
            minimized: coverMinimized)
    }

    // MARK: 标题行

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(engine.currentChapter?.title ?? engine.bookTitle)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
            Text(subtitle)
                .font(.title3)
                .foregroundStyle(.white.opacity(0.64))
                .lineLimit(1)
        }
    }

    private var subtitle: String {
        [engine.author, engine.bookTitle]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var overflowMenu: some View {
        Menu {
            Button {
                panel = .speed
            } label: {
                Label("倍速 \(speedLabel)",
                      systemImage: "gauge.with.dots.needle.33percent")
            }
            Button {
                panel = .sleep
            } label: {
                Label(sleepMenuTitle, systemImage: "timer")
            }
            Button {
                engine.skip(by: -15)
            } label: {
                Label("后退 15 秒", systemImage: "gobackward.15")
            }
            Button {
                engine.skip(by: 15)
            } label: {
                Label("快进 15 秒", systemImage: "goforward.15")
            }
            Button {
                engine.skip(by: -30)
            } label: {
                Label("后退 30 秒", systemImage: "gobackward.30")
            }
            Button {
                engine.skip(by: 30)
            } label: {
                Label("快进 30 秒", systemImage: "goforward.30")
            }
            if showLyrics {
                Section("字幕同步") {
                    Button {
                        adjustLyricOffset(by: -0.5)
                    } label: {
                        Label("字幕提前 0.5 秒", systemImage: "backward.end")
                    }
                    Button {
                        adjustLyricOffset(by: 0.5)
                    } label: {
                        Label("字幕延后 0.5 秒", systemImage: "forward.end")
                    }
                    if lyricOffset != 0 {
                        Button {
                            adjustLyricOffset(to: 0)
                        } label: {
                            Label("重置同步（当前\(lyricOffsetLabel)）",
                                  systemImage: "arrow.counterclockwise")
                        }
                    }
                    Button {
                        engine.setTranscodePreference(!engine.isTranscoded)
                        pokeControls()
                    } label: {
                        Label(engine.isTranscoded
                              ? "转码播放中（切回直链）"
                              : "转码播放（跳转更准）",
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .listenGlassDisc()
        }
    }

    private var titleRow: some View {
        HStack(alignment: .center, spacing: 14) {
            titleBlock
            Spacer(minLength: 8)
            overflowMenu
        }
    }

    private var sleepMenuTitle: String {
        engine.sleepRequest == nil ? "定时关闭" : "定时关闭（进行中）"
    }

    private var speedLabel: String {
        let speed = engine.effectiveSpeed
        return speed == speed.rounded()
            ? "\(Int(speed))×"
            : String(format: "%g×", speed)
    }

    // MARK: 章节列表（原队列位）

    private var chapterHeader: some View {
        HStack(spacing: 12) {
            thumbPlaceholder
            VStack(alignment: .leading, spacing: 2) {
                Text(engine.bookTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                Text("共 \(engine.chapters.count) 章")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
        }
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var chapterList: some View {
        VStack(spacing: 0) {
            chapterHeader
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(engine.chapters) { chapter in
                            chapterRow(chapter)
                                .id(chapter.index)
                        }
                    }
                    // 底部留白：滚到底时最后一行能完全离开下方渐隐区，
                    // 不与标题行贴在一起（Yuan 2026-12-14 反馈交汇处太挤）
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
                // 列表下缘渐隐：行在接近标题行前先淡出，不再硬切贴脸
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.86),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .top, endPoint: .bottom)
                }
                .onAppear {
                    proxy.scrollTo(engine.chapterIndex, anchor: .center)
                }
                .onChange(of: engine.chapterIndex) { _, index in
                    withAnimation(.easeInOut(duration: 0.3)) {
                        proxy.scrollTo(index, anchor: .center)
                    }
                }
                .onChange(of: showChapters) { _, isOpen in
                    if isOpen {
                        proxy.scrollTo(engine.chapterIndex, anchor: .center)
                    }
                }
            }
        }
    }

    private func chapterRow(_ chapter: ListenChapter) -> some View {
        let isCurrent = chapter.index == engine.chapterIndex
        return Button {
            engine.playChapter(chapter.index)
        } label: {
            HStack(spacing: 12) {
                Text("\(chapter.index + 1)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.45))
                    .frame(width: 28, alignment: .trailing)
                Text(chapter.title)
                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Color.accentColor : .white)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "waveform")
                        .foregroundStyle(Color.accentColor)
                        .symbolEffect(.variableColor.iterative,
                                      options: .repeating,
                                      isActive: engine.isPlaying)
                } else {
                    Text(formatListenTime(chapter.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "headphones")
                .font(.system(size: 44))
                .foregroundStyle(.white.opacity(0.6))
            Text("未在播放")
                .font(.headline)
                .foregroundStyle(.white)
            Text("从「听书」选一本书开始听。")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.6))
        }
        .padding(.horizontal, 32)
    }

    // MARK: 传输区

    /// 传输区只留上一章/播放/下一章（Yuan 2026-12-14 定，照 XMGO 的
    /// 双三角样式）；±15/±30 快进快退收进右上角「···」菜单。
    private var transportSection: some View {
        HStack(spacing: 0) {
            Spacer()
            Button {
                engine.previousChapter()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 34))
            }
            Spacer()
            Button {
                engine.togglePlayPause()
            } label: {
                ListenPlayPauseLabel(isPlaying: engine.isPlaying, glyphSize: 58)
            }
            Spacer()
            Button {
                engine.nextChapter()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 34))
            }
            Spacer()
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
    }

    private var volumeRow: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 14))
                .frame(width: 22, height: 30)
            ListenSystemVolumeSlider(engine: engine)
                .frame(height: 30)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 18))
                .frame(width: 26, height: 30)
        }
        .foregroundStyle(.white.opacity(0.55))
    }

    @ViewBuilder
    private var statusArea: some View {
        if let error = engine.errorMessage {
            HStack(spacing: 10) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                Button("重试") { engine.retry() }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
            }
        } else if let status = engine.statusMessage {
            Text(status)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.6))
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            // 左下角字幕开关：封面飞左上角、字幕占满封面区；
            // 定时关闭在右上角「···」菜单里
            lyricsButton
            Spacer()
            ListenAirPlayRoutePicker()
                .frame(width: 44, height: 44)
            Spacer()
            chaptersButton
        }
        .padding(.horizontal, 10)
    }

    private var lyricsButton: some View {
        Button {
            showLyrics.toggle()
            if showLyrics { showChapters = false }
            pokeControls()
        } label: {
            if showLyrics {
                Image(systemName: "text.bubble.fill")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.black)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color.white))
            } else {
                Image(systemName: "text.bubble")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("字幕")
    }

    private var chaptersButton: some View {
        Button {
            showChapters.toggle()
            if showChapters { showLyrics = false }
            pokeControls()
        } label: {
            if showChapters {
                Image(systemName: "list.bullet")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.black)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color.white))
            } else {
                Image(systemName: "list.bullet")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("章节")
    }
}

// MARK: - 进度区（独立子视图，tick 只刷新这里）

/// 进度区按**当前章**口径显示（Yuan 2026-12-14 定）：整本书 67 小时
/// 的剩余时间没有参考价值，听书关心的是这一章还剩多久。拖动也只在
/// 本章内 seek，跨章用上一章/下一章或章节列表。整本进度在「继续
/// 收听」卡片上看。
private struct ListenProgressSectionView: View {
    @Environment(ListenPlayerEngine.self) private var engine
    @Binding var scrubbing: Bool
    /// 拖动中的章内位置（秒）
    @Binding var scrubPosition: Double

    private var chapterDuration: Double { engine.chapterDuration }

    private var displayedPosition: Double {
        scrubbing ? scrubPosition : engine.chapterPosition
    }

    private var progressFraction: Double {
        guard chapterDuration > 0 else { return 0 }
        return min(1, max(0, displayedPosition / chapterDuration))
    }

    private var remainingTime: Double {
        max(0, chapterDuration - displayedPosition)
    }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.28))
                        .frame(height: scrubbing ? 7 : 5)
                    Capsule()
                        .fill(Color.white)
                        .frame(width: geometry.size.width * progressFraction,
                               height: scrubbing ? 7 : 5)
                    if scrubbing {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 13, height: 13)
                            .offset(x: geometry.size.width * progressFraction - 6.5)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            scrubbing = true
                            let ratio = min(1, max(0, value.location.x / geometry.size.width))
                            scrubPosition = ratio * max(chapterDuration, 1)
                        }
                        .onEnded { _ in
                            if let chapter = engine.currentChapter {
                                engine.seek(toGlobal: chapter.start + scrubPosition)
                            }
                            scrubbing = false
                        })
            }
            .frame(height: 22)
            HStack(alignment: .center) {
                Text(formatListenTime(displayedPosition))
                Spacer()
                centerBadge
                Spacer()
                Text("-" + formatListenTime(remainingTime))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.75))
        }
    }

    /// 进度条中部徽标：当前章 + 转码标记（原 XMGO 的音质徽标位）。
    @ViewBuilder
    private var centerBadge: some View {
        if !engine.chapters.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "list.number")
                    .font(.caption2.weight(.semibold))
                Text("第 \(engine.chapterIndex + 1)/\(engine.chapters.count) 章")
                    .font(.caption2.weight(.medium))
                if engine.isTranscoded {
                    Text("转码")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .listenGlassCapsule()
        }
    }
}

// MARK: - 倍速面板

private struct ListenSpeedPanel: View {
    @Environment(ListenPlayerEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss

    private let presets: [Double] = [0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        ForEach(presets, id: \.self) { preset in
                            Button {
                                engine.setSpeed(preset)
                            } label: {
                                Text(label(for: preset))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint(abs(engine.effectiveSpeed - preset) < 0.001
                                  ? .accentColor : .gray)
                        }
                    }
                } header: {
                    Text("常用倍速")
                } footer: {
                    if engine.bookId != nil {
                        Text(engine.hasBookSpeed
                             ? "倍速按书单独保存，只对本书生效。"
                             : "本书还没有单独的倍速，正在用默认倍速；在这里改动后只对本书生效。")
                    } else {
                        Text("当前没有在播的书，改动的是默认倍速。")
                    }
                }
                Section("自定义（0.5–3×）") {
                    Slider(
                        value: Binding(
                            get: { engine.effectiveSpeed },
                            set: { engine.setSpeed($0) }),
                        in: ListenPlaybackSettings.speedRange, step: 0.05)
                    Text("当前 \(label(for: engine.effectiveSpeed))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("播放倍速")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func label(for speed: Double) -> String {
        speed == speed.rounded()
            ? "\(Int(speed))×"
            : String(format: "%g×", speed)
    }
}

// MARK: - 定时关闭面板

private struct ListenSleepPanel: View {
    @Environment(ListenPlayerEngine.self) private var engine
    @Environment(ListenPlaybackSettingsStore.self) private var settingsStore
    @Environment(\.dismiss) private var dismiss

    @State private var waitForEnd = false

    private let minuteOptions = [15, 30, 45, 60]

    var body: some View {
        NavigationStack {
            Form {
                if let request = engine.sleepRequest {
                    Section {
                        Label(currentDescription(request), systemImage: "timer")
                        Button("取消定时", role: .destructive) {
                            engine.cancelSleep()
                            dismiss()
                        }
                    }
                }
                Section("倒计时") {
                    Toggle("到期后听完本章再停", isOn: $waitForEnd)
                    ForEach(minuteOptions, id: \.self) { minutes in
                        Button("\(minutes) 分钟") {
                            engine.setSleep(ListenSleepRequest(
                                mode: .afterDuration, minutes: minutes,
                                waitForEnd: waitForEnd))
                            dismiss()
                        }
                    }
                }
                Section {
                    Button("听完本章") {
                        engine.setSleep(ListenSleepRequest(mode: .endOfChapter))
                        dismiss()
                    }
                }
            }
            .navigationTitle("定时关闭")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                waitForEnd = engine.sleepRequest?.waitForEnd
                    ?? settingsStore.sleepPreset.waitForEnd
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func currentDescription(_ request: ListenSleepRequest) -> String {
        switch request.mode {
        case .endOfChapter:
            return "本章听完后暂停"
        case .afterDuration:
            if engine.sleepWaitingForEnd {
                return "定时已到，本章听完后暂停"
            }
            if let remaining = engine.sleepRemaining {
                return "还剩 \(formatListenTime(remaining)) 后暂停"
            }
            return "倒计时 \(request.minutes) 分钟"
        }
    }
}
