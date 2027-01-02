import SwiftUI

struct ReaderView: View {
    @StateObject private var model: ReaderModel
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var translation = TranslationService.shared

    @State private var showBars = true
    @State private var modeOverride: ReaderMode? = nil
    /// Chapter picker sheet (jump anywhere in the series without leaving).
    @State private var showChapterList = false
    /// Guards the "pull past bottom → next chapter" jump against re-firing.
    @State private var chapterJumpArmed = false
    /// Stops two chapter advances from overlapping (they'd fight over `index`).
    @State private var isAdvancing = false
    /// Chapter jumps stay disabled until the reader has settled after opening —
    /// the first layout pass is exactly when the bogus overshoot shows up.
    @State private var jumpAllowedAfter = Date.distantFuture
    /// 条漫模式可用宽度，量一次传给每页算原始高度。
    @State private var pageWidth: CGFloat = 0
    /// 分页模式当前页是否处于放大状态（放大时左右点击不翻页）。
    @State private var isPageZoomed = false
    @AppStorage("mangadock.readerMode") private var defaultReaderMode = ReaderMode.paged.rawValue
    /// 翻译开关在 model 上，按部记忆。
    private var translationEnabled: Bool { model.translationEnabled }
    /// 预载翻译的串行任务。翻页时取消重排，一次只推进一页。
    @State private var prefetchTask: Task<Void, Never>?
    /// 清除当前章翻译缓存的确认弹窗。
    @State private var confirmClearTranslationCache = false

    init(item: WebDAVItem, aidoku: AidokuReaderContext? = nil) {
        _model = StateObject(
            wrappedValue: ReaderModel(item: item, aidoku: aidoku))
    }

    /// Settings decides the opening mode; the toolbar toggle only overrides it
    /// for the chapter you're currently reading.
    /// 当前阅读模式。设置里定默认，顶栏按钮只覆盖当前这本。
    private var currentMode: ReaderMode {
        modeOverride ?? (ReaderMode(rawValue: defaultReaderMode) ?? .paged)
    }

    private var verticalMode: Bool { currentMode == .vertical }

    /// 日漫模式：翻页方向反转
    private var isRightToLeft: Bool { currentMode == .rightToLeft }

    /// 三种模式统一白底。
    /// 条漫原来是黑底，2.0.47 起统一成白 —— 加载提示、结尾卡、工具栏配色也跟着走浅色方案，
    /// 不然白底上的白字全看不见。
    private var pageBackground: Color { .white }

    /// 设置当前这一本的阅读模式（只覆盖本次，不改全局偏好）。
    private func setMode(_ mode: ReaderMode) {
        guard mode != currentMode else { return }
        modeOverride = mode
    }

    private var modeIcon: String {
        switch currentMode {
        case .paged: return "arrow.right"
        case .rightToLeft: return "arrow.left"
        case .vertical: return "scroll"
        }
    }

    private var readerReady: Bool {
        !model.isLoading && model.errorMessage == nil && model.pageCount > 0
    }

    var body: some View {
        ZStack {
            pageBackground.ignoresSafeArea()
            content

            if showBars {
                if readerReady {
                    bars
                } else {
                    // Loading (or failed) still needs a way out — the reader used
                    // to hide every control until the chapter finished loading.
                    loadingBar
                }
            }

            if translationEnabled {
                translationStatusOverlay
            }
        }
        // 三种模式统一白底，所以固定浅色方案：状态栏、.primary 文字才不会变成白色看不见。
        .preferredColorScheme(.light)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        // tabBar 隐藏由外层 hidesRootBar() 管（见 TabBarVisibility），
        // 这里再声明 .toolbar(.hidden) 会让 pop 回根页时底栏晚一拍出现
        .statusBarHidden(!showBars)
        .task { await reload() }
        .onChange(of: model.currentItem.url) { _ in
            // 换章：把上一话的页面状态清掉，不然读几百话会把内存攒满。
            translation.trim(keepingChapterID: model.translationChapterID)
        }
        .sheet(isPresented: $showChapterList) {
            ReaderChapterListView(chapters: model.series,
                                  currentIndex: model.seriesIndex,
                                  progress: { store.recentEntry(for: $0.url) },
                                  onPick: { index in
                                      showChapterList = false
                                      Task { await jumpToChapter(index) }
                                  })
        }
        .onChange(of: model.index) { newValue in
            guard model.pageCount > 0 else { return }
            // 翻页后新页是 fit 状态，重置放大标志（避免残留导致新页左右点击失效）。
            isPageZoomed = false
            saveProgress(page: min(newValue, model.pageCount - 1))
            model.prewarm(from: newValue + 1)
            model.prewarmPrevious(from: newValue)
            model.preloadNextChapterIfNeeded()
            // 落点页本身也要翻：以前只靠预载顺带翻到，快速翻页时预载
            // 被取消、或者这页预载失败过，落点页就没人管了。
            // translate() 内部对正在翻/已翻好的页会直接返回，不会重复跑。
            if translationEnabled, TranslationPrefs.autoTranslate {
                Task { await translateCurrentPage() }
            }
            schedulePrefetch(from: newValue)
        }
        .onDisappear {
            prefetchTask?.cancel()
            prefetchTask = nil
            guard model.pageCount > 0 else { return }
            saveProgress(page: min(model.index, model.pageCount - 1))
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if model.isLoading {
            loadingView
        } else if let error = model.errorMessage {
            errorView(error)
        } else if model.pageCount == 0 {
            errorView("这个文件里没有可显示的页面")
        } else if verticalMode {
            verticalReader
        } else {
            PagePager(model: model,
                      index: $model.index,
                      isRightToLeft: isRightToLeft,
                      onTapLeft: handleTapLeft,
                      onTapCenter: toggleBars,
                      onTapRight: handleTapRight,
                      onZoomChanged: { zoomed in
                          isPageZoomed = zoomed
                      },
                      isPageZoomed: isPageZoomed)
                .ignoresSafeArea()
        }
    }

    private var loadingView: some View {
        VStack(spacing: 18) {
            if let progress = model.downloadProgress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .frame(width: 220)
                Text("下载中 \(Int(progress * 100))%")
                    .font(.footnote)
                    .foregroundColor(.primary.opacity(0.8))
            } else {
                ProgressView()
                Text(model.statusText)
                    .font(.footnote)
                    .foregroundColor(.primary.opacity(0.8))
            }
        }
        .tint(.primary)
        .foregroundColor(.primary)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 34))
                .foregroundColor(.orange)
            Text("打不开这个文件")
                .font(.headline)
                .foregroundColor(.primary)
            Text(message)
                .font(.footnote)
                .foregroundColor(.primary.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            HStack(spacing: 12) {
                Button("重试") { Task { await reload() } }
                    .buttonStyle(.borderedProminent)
                Button("返回") { dismiss() }
                    .buttonStyle(.bordered)
                    .tint(.primary)
            }
            .padding(.top, 4)
        }
    }

    private var verticalReader: some View {
        WebtoonReaderView(model: model,
                          translation: translation,
                          pageWidth: pageWidth,
                          onTap: toggleBars,
                          onPageChange: { page in
                              guard page != model.index else { return }
                              model.index = page
                              saveProgress(page: page)
                          },
                          onNextChapter: {
                              // 底部 overshoot 换章，带防抖避免重复触发。
                              guard model.nextItem != nil, !chapterJumpArmed else { return }
                              chapterJumpArmed = true
                              Task { await goNextChapter() }
                          })
            .background(Color.white)
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { pageWidth = geo.size.width }
                        .onChange(of: geo.size.width) { _, w in pageWidth = w }
                }
            )
            .id(model.currentItem.url)
            .ignoresSafeArea()
            .onAppear {
                diag("webtoon", "appear chapter=\(model.currentItem.displayName) index=\(model.index) pages=\(model.pageCount)")
                chapterJumpArmed = false
            }
    }

    // MARK: - Tap handling

    /// While the chrome is hidden, *any* tap brings it back — you can never get
    /// stuck with an invisible toolbar.
    private func handleTapLeft() {
        if showBars { step(-1) } else { revealBars() }
    }

    private func handleTapRight() {
        if showBars { step(1) } else { revealBars() }
    }

    private func toggleBars() {
        withAnimation(.easeInOut(duration: 0.15)) { showBars.toggle() }
    }

    private func revealBars() {
        withAnimation(.easeInOut(duration: 0.15)) { showBars = true }
    }

    private func step(_ delta: Int) {
        if model.step(delta) == .loadNextChapter {
            Task { await goNextChapter() }
        }
    }

    private func goNextChapter() async {
        guard !isAdvancing else { return }
        isAdvancing = true
        defer { isAdvancing = false }
        diag("reader", "next chapter from=\(model.currentItem.displayName) index=\(model.index + 1)/\(model.pageCount)")
        saveProgress(page: max(0, model.pageCount - 1))
        resetVerticalScroll()
        _ = await model.advanceChapter(direction: 1)
    }

    /// Jumps straight to a chapter picked from the list, keeping its own saved
    /// page so "jump back to chapter 12" resumes where you stopped.
    private func jumpToChapter(_ index: Int) async {
        guard index >= 0, index < model.series.count, index != model.seriesIndex else { return }
        let target = model.series[index]
        saveProgress(page: max(0, model.index))
        chapterJumpArmed = false
        jumpAllowedAfter = Date().addingTimeInterval(0.8)

        let saved = store.recentPage(for: target.url)
        resetVerticalScroll()
        guard await model.jump(to: index, startPage: saved) else { return }
    }

    /// 换章前复位换章防抖标志。UIKit 方案里换章由 `.id(item.url)` 触发
    /// WebtoonReaderView 重建，滚动/缩放自动归零，无需手动处理。
    private func resetVerticalScroll() {
        chapterJumpArmed = false
    }

    private func goPreviousChapter() async {
        guard !isAdvancing else { return }
        isAdvancing = true
        defer { isAdvancing = false }
        diag("reader", "prev chapter from=\(model.currentItem.displayName) index=\(model.index + 1)/\(model.pageCount)")
        saveProgress(page: max(0, model.index))
        resetVerticalScroll()
        _ = await model.advanceChapter(direction: -1)
    }

    // MARK: - Chrome (Liquid Glass on iOS 26)

    /// Minimal chrome while a chapter is loading or has failed.
    ///
    /// The back button has to work at all times — this reader hides the
    /// navigation bar, so before this existed a slow chapter download left you
    /// staring at a spinner with no way out.
    private var loadingBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                iconButton("chevron.left") { dismiss() }

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.currentItem.displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(model.errorMessage == nil ? "正在加载…" : "加载失败")
                        .font(.caption2)
                        .foregroundColor(.primary.opacity(0.6))
                }

                Spacer(minLength: 4)

                if model.errorMessage == nil {
                    ProgressView().tint(.primary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            Spacer()
        }
    }

    private var bars: some View {
        VStack(spacing: 0) {
            topBar
                .padding(.horizontal, 12)
                .padding(.top, 8)

            Spacer()

            HStack {
                Spacer()
                bottomBar
                Spacer()
            }
            .padding(.bottom, 10)
        }
        .transition(.opacity)
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            iconButton("chevron.left") { dismiss() }
            VStack(alignment: .leading, spacing: 1) {
                Text(model.currentItem.displayName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(pageLabel)
                        .font(.caption2)
                    if !model.chapterLabel.isEmpty {
                        Text(model.chapterLabel)
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.12), in: Capsule())
                    }
                    if model.enhance {
                        Text(enhanceBadgeText)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.primary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.orange, in: Capsule())
                    }
                }
                .foregroundColor(.primary.opacity(0.65))
            }

            Spacer(minLength: 4)

            iconButton("list.bullet") { showChapterList = true }
                .accessibilityLabel("章节列表")
            translateButton()
            enhanceMenuButton()
            modeMenuButton()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .glassPanel(cornerRadius: 22)
    }

    private var pageLabel: String {
        if model.isOnChapterEndCard {
            return "本话看完"
        }
        return "第 \(model.index + 1) / \(model.pageCount) 页"
    }

    /// Paged mode needs five controls; vertical scrolling only ever needs chapter
    /// jumps and a way to hide the chrome. Keep the pill hugging its content.
    private var bottomBar: some View {
        HStack(spacing: 2) {
            if verticalMode {
                chapterButton("chevron.up.2", enabled: model.previousItem != nil) {
                    Task { await goPreviousChapter() }
                }
                iconButton("eye.slash") { hideBars() }
                chapterButton("chevron.down.2", enabled: model.nextItem != nil) {
                    Task { await goNextChapter() }
                }
            } else {
                pagingButton("backward.end") { step(-10) }
                pagingButton("chevron.left") { step(-1) }
                iconButton("eye.slash") { hideBars() }
                pagingButton("chevron.right") { step(1) }
                pagingButton("forward.end") { step(10) }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .glassPanel(cornerRadius: 22)
    }

    private func hideBars() {
        withAnimation(.easeInOut(duration: 0.15)) { showBars = false }
    }

    /// 阅读模式三选一。原来是点一下循环切换 —— 得先知道顺序才用得明白，
    /// 干脆直接列出来，选哪个是哪个。
    private func modeMenuButton() -> some View {
        Menu {
            ForEach(ReaderMode.allCases) { mode in
                Button {
                    setMode(mode)
                } label: {
                    if mode == currentMode {
                        Label(mode.title, systemImage: "checkmark")
                    } else {
                        Text(mode.title)
                    }
                }
            }
        } label: {
            Image(systemName: modeIcon)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 40, height: 34)
                .foregroundColor(.primary)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("阅读模式：\(currentMode.title)")
    }

    private func iconButton(_ name: String, active: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 34)
                .foregroundColor(active ? .orange : .primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// ✨ button as a three-state menu: off / AI 2x / AI 4x. Falls back to the
    /// plain toggle when no AI model is bundled.
    private func enhanceMenuButton() -> some View {
        let label = Image(systemName: "wand.and.stars")
            .font(.system(size: 15, weight: .semibold))
            .frame(width: 36, height: 34)
            .foregroundColor(model.enhance ? .orange : .primary)
            .contentShape(Rectangle())

        return Group {
            if ImageEnhancer.hasAIModel {
                Menu {
                    Button {
                        model.setEnhance(on: false)
                    } label: {
                        Label("关闭增强", systemImage: model.enhance ? "circle" : "checkmark.circle.fill")
                    }
                    Button {
                        model.setEnhance(on: true, scale: .two)
                    } label: {
                        Label("AI 超分 2 倍", systemImage: isEnhance(.two) ? "checkmark.circle.fill" : "circle")
                    }
                    Button {
                        model.setEnhance(on: true, scale: .four)
                    } label: {
                        Label("AI 超分 4 倍", systemImage: isEnhance(.four) ? "checkmark.circle.fill" : "circle")
                    }
                } label: { label }
            } else {
                Button { model.toggleEnhance() } label: { label }
                    .buttonStyle(.plain)
            }
        }
    }

    private func isEnhance(_ scale: AIEnhancer.Scale) -> Bool {
        model.enhance && model.aiScale == scale.rawValue
    }

    private var enhanceBadgeText: String {
        guard ImageEnhancer.hasAIModel else { return "增强" }
        return "AI \(model.aiScale)x"
    }

    private func pagingButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 44, height: 34)
                .foregroundColor(.primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func chapterButton(_ name: String, enabled: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 40, height: 34)
                .foregroundColor(.primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.3)
    }

    // MARK: - 翻译

    private var currentPageKey: String {
        let page = min(max(model.index, 0), max(0, model.pageCount - 1))
        return TranslationService.key(chapterID: model.translationChapterID, page: page)
    }

    private var currentPagePhase: TranslationPhase {
        translation.state(for: currentPageKey).phase
    }

    /// 状态角标：识别中 / 翻译中 / 失败原因。贴在底部工具栏上方，
    /// 不挡画面中间的内容，也不会被 toolbar 盖住。
    private var translationStatusOverlay: some View {
        VStack {
            Spacer()
            TranslationStatusBadge(phase: currentPagePhase)
                .padding(.bottom, showBars ? 78 : 24)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    /// 翻译开关。开着时图标变橙，再点一下关掉 —— 关掉后画面立刻恢复原样，
    /// 译文层是纯叠加，不动原图一个像素。
    private func translateButton() -> some View {
        Button {
            toggleTranslation()
        } label: {
            Image(systemName: "translate")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 34)
                .foregroundColor(translationEnabled ? .orange : .primary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(translationEnabled ? "关闭翻译" : "翻译这一页")
        .contextMenu {
            // 本部识别语言（按部记忆，不用去设置里改全局的）
            Section("识别语言（本部）") {
                ForEach(TranslationSourceHint.allCases) { hint in
                    Button {
                        pickTranslationSourceHint(hint)
                    } label: {
                        if hint == model.translationSourceHint {
                            Label(hint.title, systemImage: "checkmark")
                        } else {
                            Text(hint.title)
                        }
                    }
                }
            }
            Button {
                Task { await translateCurrentPage(force: true) }
            } label: {
                Label("重新识别这一页", systemImage: "arrow.clockwise")
            }
            Button(role: .destructive) {
                confirmClearTranslationCache = true
            } label: {
                Label("清除本章翻译缓存", systemImage: "trash")
            }
        }
        .confirmationDialog("清除本章翻译缓存？",
                            isPresented: $confirmClearTranslationCache,
                            titleVisibility: .visible) {
            Button("清除", role: .destructive) { clearSeriesTranslationCache() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前这一章的识别结果和译文（所有语言）都会删掉，下次打开重新识别、重新翻译。其他章节不受影响。")
        }
    }

    /// 换本部识别语言：记下来。旧识别结果是按旧语言认的，
    /// 当前章缓存（识别+译文）一并清掉，开着翻译就立刻重认重翻。
    private func pickTranslationSourceHint(_ hint: TranslationSourceHint) {
        guard hint != model.translationSourceHint else { return }
        model.setTranslationSourceHint(hint)
        TranslationCache.clear(chapters: [model.translationChapterID])
        translation.invalidate(chapterIDs: [model.translationChapterID])
        guard translationEnabled else { return }
        Task { await translateCurrentPage() }
        schedulePrefetch(from: model.index)
    }

    /// 清当前章的翻译缓存（磁盘 + 内存），开着翻译就重翻当前页。
    private func clearSeriesTranslationCache() {
        let chapterIDs = [model.translationChapterID]
        TranslationCache.clear(chapters: chapterIDs)
        translation.invalidate(chapterIDs: chapterIDs)
        guard translationEnabled else { return }
        Task { await translateCurrentPage() }
        schedulePrefetch(from: model.index)
    }

    private func toggleTranslation() {
        model.setTranslationEnabled(!translationEnabled)
        guard translationEnabled else {
            prefetchTask?.cancel()
            prefetchTask = nil
            return
        }
        Task { await translateCurrentPage() }
        schedulePrefetch(from: model.index)
    }

    /// 预载：当前页翻完，后台串行把后面几页也翻好，翻到那页直接出译文。
    ///
    /// 串行是有意的 —— 几页同时跑 OCR 就是 2.9 之前那个「一直识别中」。
    /// 翻页时取消上一轮，从新位置重排。
    private func schedulePrefetch(from page: Int) {
        prefetchTask?.cancel()
        prefetchTask = nil

        let count = TranslationPrefs.prefetchCount
        guard translationEnabled, count > 0 else { return }
        let total = model.pageCount
        guard total > 0 else { return }
        let chapterID = model.translationChapterID

        prefetchTask = Task {
            for offset in 1...count {
                if Task.isCancelled { return }
                let target = page + offset
                guard target >= 0, target < total else { return }

                let key = TranslationService.key(chapterID: chapterID, page: target)
                // 只推进「还没开始过」的页：翻好的跳过、正在翻的跳过、
                // 失败过的也跳过 —— 预载不该拿失败页反复重试烧 token。
                guard translation.state(for: key).phase == .idle else { continue }

                guard let data = await model.rawPageData(at: target) else { continue }
                if Task.isCancelled { return }
                await translation.translate(chapterID: chapterID, page: target, data: data,
                                                sourceHint: model.translationSourceHint)
            }
        }
    }

    private func translateCurrentPage(force: Bool = false) async {
        guard model.pageCount > 0 else { return }
        let page = min(max(model.index, 0), model.pageCount - 1)
        guard let data = await model.rawPageData(at: page) else { return }
        await translation.translate(chapterID: model.translationChapterID,
                                    page: page,
                                    data: data,
                                    sourceHint: model.translationSourceHint,
                                    force: force)
    }

    // MARK: - Loading

    private func reload() async {
        jumpAllowedAfter = Date().addingTimeInterval(0.8)
        if model.aidoku != nil {
            await model.startAidoku()
            return
        }
        if model.currentItem.url.isFileURL {
            await model.startLocal(startPage: store.recentPage(for: model.currentItem.url))
            return
        }
        // 按当前这本的 URL 选源：Komga 的书走 Komga，其余走 WebDAV
        guard let client = store.client(for: model.currentItem.url) else {
            model.errorMessage = "这套服务器还没配置好"
            model.isLoading = false
            return
        }
        await model.start(client: client, startPage: store.recentPage(for: model.currentItem.url))
    }

    private func saveProgress(page: Int) {
        if let aidoku = model.aidoku {
            aidoku.onProgress(model.seriesIndex, page)
            return
        }
        store.recordPage(url: model.currentItem.url,
                         name: model.currentItem.displayName,
                         page: page,
                         pageCount: model.pageCount,
                         isFolder: model.currentItem.isDirectory)
    }
}
