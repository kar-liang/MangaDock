import SwiftUI
import UIKit

// MARK: - 图源阅读页（干净房间重构）
//
// 功能对标 Aidoku 阅读页（GPLv3，只学功能与交互，代码自研）：
// - 三种模式：条漫纵向 / 分页左→右 / 分页右→左（日漫），按漫画记忆
// - 分页点按分区：左/右翻页（方向随模式），中间唤出工具栏；
//   最后一页再往后点进下一章，第一页往前点回上一章
// - 分页双指缩放 + 双击放大/还原，放大后拖动平移
// - 底栏页码滑杆拖动跳页，预加载后续 3 页图
// chapters 传入阅读顺序（最早→最新）。

enum AidokuReaderMode: String, CaseIterable {
    case vertical
    case pagedLTR
    case pagedRTL

    var label: String {
        switch self {
        case .vertical: return "条漫纵向"
        case .pagedLTR: return "分页 · 左到右"
        case .pagedRTL: return "分页 · 右到左"
        }
    }

    var icon: String {
        switch self {
        case .vertical: return "arrow.up.and.down"
        case .pagedLTR: return "arrow.right"
        case .pagedRTL: return "arrow.left"
        }
    }
}

struct AidokuReaderView: View {
    let source: InstalledAidokuSource
    let manga: AidokuManga
    let chapters: [AidokuChapter]
    let startIndex: Int
    let startPage: Int
    let runner: AidokuSourceRunner

    @Environment(\.dismiss) private var dismiss
    // 不用 @ObservedObject：recordProgress 会发布 shelf 变化，
    // 观察它会让阅读页每翻一页就整页重渲染
    private let store = AidokuSourceStore.shared

    @State private var currentIndex: Int
    @State private var pages: [AidokuPage] = []
    @State private var currentPage: Int
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showBars = true
    @State private var didInitialLoad = false
    /// 续读恢复位置完成前不记录进度，免得首屏把已存进度冲掉
    @State private var didRestoreScroll: Bool
    /// 章节切换代次：快速连点时旧请求回来要丢弃
    @State private var loadToken = 0
    @State private var mode: AidokuReaderMode
    /// 滑杆拖动中的预览页（松手才跳）
    @State private var sliderPage: Double?

    init(source: InstalledAidokuSource, manga: AidokuManga,
         chapters: [AidokuChapter], startIndex: Int, startPage: Int,
         runner: AidokuSourceRunner) {
        self.source = source
        self.manga = manga
        self.chapters = chapters
        self.startIndex = startIndex
        self.startPage = startPage
        self.runner = runner
        _currentIndex = State(initialValue: min(max(startIndex, 0),
                                                max(chapters.count - 1, 0)))
        _currentPage = State(initialValue: max(startPage, 0))
        _didRestoreScroll = State(initialValue: startPage <= 0)
        let key = "mangadock.aidoku.readerMode.\(source.id).\(manga.key)"
        let saved = UserDefaults.standard.string(forKey: key)
        _mode = State(initialValue:
            AidokuReaderMode(rawValue: saved ?? "") ?? .vertical)
    }

    private var currentChapter: AidokuChapter? {
        chapters.indices.contains(currentIndex) ? chapters[currentIndex] : nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            content
            if showBars {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    if !pages.isEmpty {
                        bottomBar
                    }
                }
                .transition(.opacity)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(!showBars)
        .task {
            guard !didInitialLoad else { return }
            didInitialLoad = true
            await loadChapter(index: currentIndex, startPage: startPage)
        }
        .onChange(of: mode) { _, newMode in
            let key = "mangadock.aidoku.readerMode.\(source.id).\(manga.key)"
            UserDefaults.standard.set(newMode.rawValue, forKey: key)
            didRestoreScroll = true
        }
        .onChange(of: currentPage) { _, page in
            recordProgress(page: page)
            preload(from: page)
        }
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        if isLoading && pages.isEmpty {
            VStack(spacing: 12) {
                ProgressView().tint(.white)
                Text("正在加载页面…")
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.75))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage, pages.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundColor(.orange)
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Button("重试") {
                    Task { await loadChapter(index: currentIndex,
                                             startPage: 0) }
                }
                .buttonStyle(.borderedProminent)
                .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if pages.isEmpty {
            VStack(spacing: 14) {
                Text("这一章没有页面。")
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.75))
                Button("重试") {
                    Task { await loadChapter(index: currentIndex,
                                             startPage: 0) }
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if mode == .vertical {
            verticalScrollView
        } else {
            pagedView
        }
    }

    // MARK: 条漫纵向

    private var verticalScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // 条漫切片无缝拼接，不要留缝隙
                LazyVStack(spacing: 0) {
                    ForEach(Array(pages.enumerated()),
                            id: \.offset) { index, page in
                        pageView(page)
                            .id(index)
                            .frame(maxWidth: .infinity)
                            .onAppear { pageAppeared(index) }
                    }
                    chapterFooter
                }
            }
            .id(currentIndex)
            .onTapGesture { toggleBars() }
            .onAppear {
                if !didRestoreScroll {
                    proxy.scrollTo(currentPage, anchor: .top)
                    didRestoreScroll = true
                }
            }
            .onChange(of: sliderPage) { _, value in
                // 滑杆松手（变 nil）时跳到目标页
                if value == nil {
                    proxy.scrollTo(currentPage, anchor: .top)
                }
            }
        }
    }

    // MARK: 分页

    private var pagedView: some View {
        GeometryReader { geo in
            TabView(selection: $currentPage) {
                ForEach(Array(pages.enumerated()),
                        id: \.offset) { index, page in
                    ZoomablePageView {
                        pageView(page, paged: true)
                    }
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            // 右到左：翻转布局方向，滑动方向与页序随之反转
            .environment(\.layoutDirection,
                         mode == .pagedRTL ? .rightToLeft : .leftToRight)
            .overlay {
                // 点按分区：左右翻页、中间工具栏。
                // 用透明层接点按，不挡滑动（TabView 手势优先）
                HStack(spacing: 0) {
                    Color.clear
                        .frame(width: geo.size.width * 0.3)
                        .contentShape(Rectangle())
                        .onTapGesture { tapZone(left: true) }
                    Color.clear
                        .frame(width: geo.size.width * 0.4)
                        .contentShape(Rectangle())
                        .onTapGesture { toggleBars() }
                    Color.clear
                        .frame(width: geo.size.width * 0.3)
                        .contentShape(Rectangle())
                        .onTapGesture { tapZone(left: false) }
                }
            }
        }
        .ignoresSafeArea()
    }

    private func tapZone(left: Bool) {
        // LTR：右=下一页；RTL：左=下一页
        let forward = (mode == .pagedLTR) != left
        if forward {
            if currentPage + 1 < pages.count {
                withAnimation { currentPage += 1 }
            } else if currentIndex + 1 < chapters.count {
                switchChapter(to: currentIndex + 1)
            }
        } else {
            if currentPage > 0 {
                withAnimation { currentPage -= 1 }
            } else if currentIndex > 0 {
                switchChapter(to: currentIndex - 1)
            }
        }
    }

    private func toggleBars() {
        withAnimation(.easeInOut(duration: 0.15)) {
            showBars.toggle()
        }
    }

    // MARK: - 单页

    @ViewBuilder
    private func pageView(_ page: AidokuPage,
                          paged: Bool = false) -> some View {
        switch page.content {
        case .url(let urlString, let context):
            AidokuPageImageView(runner: runner,
                                urlString: urlString,
                                context: context,
                                paged: paged)
        case .text(let text):
            Text(text)
                .font(.body)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 8,
                                                 style: .continuous))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        case .image:
            unsupportedPage(text: "这一页是图源内嵌图片，暂不支持显示。")
        case .zip:
            unsupportedPage(text: "这一页在 zip 包里，暂不支持显示。")
        }
    }

    private func unsupportedPage(text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.title3)
            Text(text)
                .font(.caption)
                .multilineTextAlignment(.center)
        }
        .foregroundColor(.white.opacity(0.5))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .padding(.horizontal, 32)
    }

    /// 章末下一章入口（条漫模式）。
    @ViewBuilder
    private var chapterFooter: some View {
        if currentIndex + 1 < chapters.count {
            Button {
                switchChapter(to: currentIndex + 1)
            } label: {
                Label("下一章：\(chapters[currentIndex + 1].displayTitle)",
                      systemImage: "arrow.right.circle")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
        } else {
            Text("已经是最后一章了")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.5))
                .frame(maxWidth: .infinity, minHeight: 52)
                .padding(.vertical, 20)
        }
    }

    // MARK: - 顶栏 / 底栏

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("关闭阅读页")

            Text(currentChapter?.displayTitle ?? manga.title)
                .font(.footnote.weight(.medium))
                .foregroundColor(.white)
                .lineLimit(1)

            Spacer(minLength: 8)

            Menu {
                ForEach(AidokuReaderMode.allCases, id: \.self) { item in
                    Button {
                        mode = item
                    } label: {
                        Label(item.label,
                              systemImage: mode == item
                                  ? "checkmark" : item.icon)
                    }
                }
            } label: {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("阅读模式")

            if !pages.isEmpty {
                Text("\(currentPage + 1)/\(pages.count)")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundColor(.white.opacity(0.85))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.75), .clear],
                           startPoint: .top, endPoint: .bottom)
        )
    }

    private var bottomBar: some View {
        VStack(spacing: 2) {
            if pages.count > 1 {
                HStack(spacing: 10) {
                    Text("\(Int(sliderPage ?? Double(currentPage)) + 1)")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 36, alignment: .trailing)
                    Slider(
                        value: Binding(
                            get: { sliderPage ?? Double(currentPage) },
                            set: { sliderPage = $0 }),
                        in: 0...Double(pages.count - 1),
                        step: 1
                    ) { editing in
                        if !editing, let target = sliderPage {
                            currentPage = Int(target)
                            sliderPage = nil
                        }
                    }
                    .tint(.white)
                    .environment(\.layoutDirection,
                                 mode == .pagedRTL
                                     ? .rightToLeft : .leftToRight)
                    Text("\(pages.count)")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 36, alignment: .leading)
                }
                .padding(.horizontal, 8)
            }
            HStack(spacing: 12) {
                chapterSwitchButton(title: "上一章",
                                    systemImage: "chevron.left",
                                    targetIndex: currentIndex - 1)
                Spacer()
                chapterSwitchButton(title: "下一章",
                                    systemImage: "chevron.right",
                                    targetIndex: currentIndex + 1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassPanel(cornerRadius: 16)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func chapterSwitchButton(title: String, systemImage: String,
                                     targetIndex: Int) -> some View {
        let enabled = chapters.indices.contains(targetIndex) && !isLoading
        return Button {
            switchChapter(to: targetIndex)
        } label: {
            Label(title, systemImage: systemImage)
                .font(.footnote.weight(.medium))
                .foregroundColor(.white)
                .frame(minWidth: 96, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    // MARK: - 加载 / 进度 / 预加载

    private func switchChapter(to index: Int) {
        guard chapters.indices.contains(index),
              index != currentIndex else { return }
        didRestoreScroll = true
        Task { await loadChapter(index: index, startPage: 0) }
    }

    @MainActor
    private func loadChapter(index: Int, startPage: Int) async {
        guard chapters.indices.contains(index) else {
            errorMessage = "章节不存在。"
            return
        }
        loadToken += 1
        let token = loadToken
        currentIndex = index
        currentPage = max(startPage, 0)
        isLoading = true
        errorMessage = nil
        pages = []
        do {
            let fetched = try await runner.pageList(
                manga: manga, chapter: chapters[index])
            guard token == loadToken else { return }
            pages = fetched
            if currentPage >= fetched.count {
                currentPage = max(fetched.count - 1, 0)
            }
            preload(from: currentPage)
        } catch {
            guard token == loadToken else { return }
            errorMessage = error.localizedDescription
        }
        if token == loadToken {
            isLoading = false
        }
    }

    private func pageAppeared(_ index: Int) {
        guard didRestoreScroll else { return }
        if currentPage != index {
            currentPage = index
        }
    }

    private func recordProgress(page: Int) {
        guard didRestoreScroll, let chapter = currentChapter,
              pages.indices.contains(page) else { return }
        store.recordProgress(sourceID: source.id,
                             manga: manga,
                             chapter: chapter,
                             page: page)
    }

    /// 预加载后续 3 页图进缓存，翻页不等待。
    private func preload(from page: Int) {
        for index in (page + 1)...(page + 3) {
            guard pages.indices.contains(index),
                  case .url(let urlString, let context) =
                    pages[index].content else { continue }
            Task {
                _ = try? await runner.fetchImage(urlString: urlString,
                                                 context: context)
            }
        }
    }
}

// MARK: - 分页缩放容器

/// 双指缩放 + 双击放大/还原 + 放大后拖动平移。
/// 未放大时不拦截手势，TabView 滑动翻页照常。
private struct ZoomablePageView<Content: View>: View {
    @ViewBuilder var content: () -> Content

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        content()
            .scaleEffect(scale)
            .offset(offset)
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        scale = min(max(lastScale * value, 1), 4)
                    }
                    .onEnded { _ in
                        lastScale = scale
                        if scale <= 1 { reset() }
                    }
            )
            .simultaneousGesture(
                DragGesture()
                    .onChanged { value in
                        guard scale > 1 else { return }
                        offset = CGSize(
                            width: lastOffset.width + value.translation.width,
                            height: lastOffset.height
                                + value.translation.height)
                    }
                    .onEnded { _ in
                        lastOffset = offset
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if scale > 1 {
                        reset()
                    } else {
                        scale = 2
                        lastScale = 2
                    }
                }
            }
    }

    private func reset() {
        scale = 1
        lastScale = 1
        offset = .zero
        lastOffset = .zero
    }
}

// MARK: - 阅读页单页图

/// 一页漫画图。条漫模式按真实比例占位无缝拼接；
/// 分页模式整屏 fit。经 runner.fetchImage 下载（改写+缓存）。
private struct AidokuPageImageView: View {
    let runner: AidokuSourceRunner
    let urlString: String
    let context: [String: String]?
    var paged: Bool = false

    @State private var image: UIImage?
    @State private var failed = false
    @State private var aspect: CGFloat?
    @State private var retryCount = 0

    var body: some View {
        ZStack {
            Color.black
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else if failed {
                Button {
                    retryCount += 1
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.title3)
                        Text("这张图加载失败，点按重试")
                            .font(.caption2)
                    }
                    .foregroundColor(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, minHeight: 160)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                ProgressView()
                    .tint(.white.opacity(0.7))
            }
        }
        .modifier(PageLayoutModifier(paged: paged, aspect: aspect))
        .clipped()
        .task(id: "\(urlString)#\(retryCount)") {
            await load()
        }
    }

    private func load() async {
        image = nil
        failed = false
        aspect = nil
        do {
            let data = try await runner.fetchImage(urlString: urlString,
                                                   context: context)
            guard !Task.isCancelled else { return }
            if let decoded = UIImage(data: data) {
                image = decoded
                if decoded.size.height > 0 {
                    aspect = decoded.size.width / decoded.size.height
                }
            } else {
                failed = true
            }
        } catch {
            if !Task.isCancelled {
                failed = true
            }
        }
    }
}

private struct PageLayoutModifier: ViewModifier {
    let paged: Bool
    let aspect: CGFloat?

    func body(content: Content) -> some View {
        if paged {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            content
                .aspectRatio(aspect ?? 0.7, contentMode: .fit)
                .frame(maxWidth: .infinity)
        }
    }
}
