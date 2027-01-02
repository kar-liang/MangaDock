import Foundation
import UIKit

/// 翻译流水线的编排：OCR → 缓存 → 大模型翻译 → 回填。
/// 只保留大模型引擎（Yuan 2026-12-31 定），系统端上翻译已移除。
///
/// **不加类级 `@MainActor`**（跟 `DownloadStore` 一个理由）：视图要在存储属性
///    初始化器里写 `@ObservedObject private var x = TranslationService.shared`，
///    那是非隔离上下文，main-actor 隔离的单例在那儿编不过。改成只给会写
///    published 状态的方法单独标 `@MainActor`。
///
/// 队列串行推进：入队即起 pump，pumping 锁保证同一批不重复翻。
final class TranslationService: ObservableObject {

    static let shared = TranslationService()

    /// 以 `章节ID#页号` 为键的页面状态。
    @Published private(set) var pages: [String: PageTranslationState] = [:]

    private var queue: [Job] = []
    private var inFlight: Set<String> = []
    private var pumping = false

    private struct Job {
        let key: String
        let chapter: String
        let page: Int
        let blocks: [TextBlock]
        let target: TranslationTarget
        /// 已经补翻过几次。漏条补翻靠它收口，超了就老实报失败，
        /// 不能无限重试烧 token。
        var attempt: Int = 0
    }

    /// 一页最多补翻几次（首次不算）。模型偶尔漏掉尾部几条是常态，
    /// 把漏的单独再发一次，量小、又不容易再漏。
    private static let maxRetries = 2

    private init() {}

    // MARK: - 键

    static func key(chapterID: String, page: Int) -> String {
        chapterID + "#" + String(page)
    }

    @MainActor
    func state(for key: String) -> PageTranslationState {
        pages[key] ?? PageTranslationState()
    }

    // MARK: - 对外入口

    /// 翻一页。已经翻过、正在翻、或者用户没开翻译时直接返回。
    ///
    /// - Parameters:
    ///   - chapterID: 章节稳定 ID，用于缓存键（图源须带 mangaKey，
    ///     否则同源不同漫画的同序号章节会串缓存）。
    ///   - page: 页号（0 起）。
    ///   - data: 这一页的原始图片数据。
    ///   - force: 忽略已有结果重新识别（长按「重新识别这一页」）。
    @MainActor
    func translate(chapterID: String,
                   page: Int,
                   data: Data,
                   sourceHint: TranslationSourceHint,
                   force: Bool = false) async {
        let key = Self.key(chapterID: chapterID, page: page)
        if inFlight.contains(key) { return }
        if !force, pages[key]?.phase == .ready { return }

        inFlight.insert(key)
        defer { inFlight.remove(key) }

        let target = TranslationPrefs.target

        // 缓存优先：本地有就立刻显示，别让用户对着空白等识别。
        let cachedBlocks = force ? nil : TranslationCache.loadOCR(chapter: chapterID, page: page)
        if cachedBlocks == nil {
            pages[key] = PageTranslationState(blocks: [], phase: .recognizing)
        }

        var blocks: [TextBlock]
        if let cachedBlocks {
            blocks = cachedBlocks
        } else {
            guard let image = await Self.decodeForOCR(data) else {
                pages[key] = PageTranslationState(blocks: [], phase: .failed("这一页解不出图片"))
                return
            }
            let hint = sourceHint
            let refine = TranslationPrefs.refineSmallText
            let result = await Self.recognizeWithTimeout(image: image, hint: hint, refine: refine)
            guard let result else {
                pages[key] = PageTranslationState(
                    blocks: [],
                    phase: .failed("识别超时 \(Int(Self.timeout(for: image)))s，关掉「小字二次识别」再试")
                )
                return
            }

            blocks = result.blocks
            guard !blocks.isEmpty else {
                pages[key] = PageTranslationState(blocks: [], phase: .failed("这一页没找到可识别的文字"))
                return
            }
            TranslationCache.storeOCR(chapter: chapterID, page: page, blocks: blocks)
        }

        // 译文缓存：换目标语言才重翻，换页不用。
        let cachedTranslations = TranslationCache.loadTranslations(chapter: chapterID,
                                                                   page: page,
                                                                   target: target.rawValue)
        if !cachedTranslations.isEmpty {
            for index in blocks.indices {
                if let text = cachedTranslations[blocks[index].id] {
                    blocks[index].translated = text
                }
            }
            if blocks.allSatisfy({ $0.isTranslated }) {
                pages[key] = PageTranslationState(blocks: blocks, phase: .ready)
                return
            }
        }

        pages[key] = PageTranslationState(blocks: blocks, phase: .translating)

        enqueue(Job(key: key,
                    chapter: chapterID,
                    page: page,
                    blocks: blocks.filter { !$0.isTranslated },
                    target: target))
    }

    /// 换章时清掉别的章节的状态，避免长年累月攒在内存里。
    @MainActor
    func trim(keepingChapterID: String) {
        let prefix = keepingChapterID + "#"
        pages = pages.filter { $0.key.hasPrefix(prefix) }
    }

    @MainActor
    func clearState() {
        pages.removeAll()
    }

    /// 作废指定章节的内存状态与排队任务：换翻译语言、清缓存后调用，
    /// 下次触发时按新语言/新缓存重新走。正在跑的那一页不打断，
    /// 它落盘的是旧语言译文文件，不影响新语言读取。
    @MainActor
    func invalidate(chapterIDs: [String]) {
        let prefixes = chapterIDs.map { $0 + "#" }
        pages = pages.filter { entry in
            !prefixes.contains { entry.key.hasPrefix($0) }
        }
        queue.removeAll { job in chapterIDs.contains(job.chapter) }
    }

    // MARK: - 队列

    @MainActor
    private func enqueue(_ job: Job) {
        queue.removeAll { $0.key == job.key }
        queue.append(job)

        Task { @MainActor [weak self] in
            await self?.pump()
        }
    }

    @MainActor
    private func pump() async {
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }

        while !queue.isEmpty {
            let job = queue.removeFirst()
            await performLLM(job)
        }
    }

    /// 大模型路径。一页一次请求，把整页台词一起送过去 ——
    /// 有上下文，人称和语气比逐条翻连贯得多。
    @MainActor
    private func performLLM(_ job: Job) async {
        do {
            let map = try await LLMTranslator.translate(blocks: job.blocks,
                                                        config: TranslationPrefs.llmConfig,
                                                        target: job.target)
            apply(map, to: job)
        } catch {
            pages[job.key] = PageTranslationState(
                blocks: job.blocks,
                phase: .failed(Self.describeLLM(error))
            )
        }
    }

    /// 回填译文 + 写缓存 + 收尾状态。每次翻译结果都落磁盘缓存，
    /// 重开同一话直接命中，不再重复请求大模型。
    ///
    /// 漏条不再直接判失败：模型（尤其一页台词多时）经常漏掉尾部几条，
    /// 而块是按从上到下排的，漏的正好是下半页 —— 以前这里一漏就把整页
    /// 标成 failed，阅读器又只翻 idle 的页，这一页就永远停在半翻状态、
    /// 队列径直去翻下一页。现在把没翻出来的块单独凑一个补翻 job 重新入队
    /// （量小，模型不容易再漏），补 `maxRetries` 次还漏才报失败。
    @MainActor
    private func apply(_ translations: [Int: String], to job: Job) {
        if !translations.isEmpty {
            TranslationCache.storeTranslations(chapter: job.chapter,
                                               page: job.page,
                                               target: job.target.rawValue,
                                               translations: translations)
        }

        // 合并回这一页的完整状态（队列里的 blocks 只有未翻译的，之前已翻的在 pages 里）。
        var state = pages[job.key] ?? PageTranslationState(blocks: job.blocks, phase: .translating)
        for index in state.blocks.indices {
            if let text = translations[state.blocks[index].id] {
                state.blocks[index].translated = text
            }
        }
        let missing = state.blocks.filter { !$0.isTranslated }

        guard !missing.isEmpty else {
            state.phase = .ready
            pages[job.key] = state
            return
        }

        if job.attempt < Self.maxRetries {
            state.phase = .translating
            pages[job.key] = state
            diagAsync("translate", "retry missing \(missing.count) blocks page=\(job.page) attempt=\(job.attempt + 1)")
            enqueue(Job(key: job.key,
                        chapter: job.chapter,
                        page: job.page,
                        blocks: missing,
                        target: job.target,
                        attempt: job.attempt + 1))
            return
        }

        state.phase = .failed(translations.isEmpty && state.blocks.allSatisfy { !$0.isTranslated }
                              ? "没拿到译文"
                              : "有一部分没翻出来")
        pages[job.key] = state
    }

    // MARK: - 辅助

    /// OCR 用的图不能用显示用的（那张已经降采样到屏幕分辨率，小字早糊了），
    /// 但也不能直接用原图（4000px 整页要跑三四秒）。短边 1800 是实测的平衡点。
    private static func decodeForOCR(_ data: Data) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            ImageDecoder.downsample(data, maxPixelSize: 1800)
        }.value
    }

    /// 识别总超时（秒，普通页）。
    ///
    /// Vision 在超大页面上（超长条漫、扫描件）可能跑几十秒。不设上限的话界面
    /// 会永远停在「识别文字…」，用户根本分不清是在跑还是已经卡死 ——
    /// 这一版就是被这个坑到的。宁可超时报错，让人知道发生了什么。
    private static let ocrTimeout: Double = 30

    /// 这一页的实际超时：长图是分片识别的，片数越多活越多，
    /// 还按 30 秒一刀切的话，分片修好了下半页、又会整页超时失败。
    /// 每多一片加 20 秒，总上限 120 秒。
    private static func timeout(for image: UIImage) -> Double {
        guard let cgImage = image.cgImage else { return ocrTimeout }
        let tiles = ComicOCR.tileCount(pixelWidth: cgImage.width, pixelHeight: cgImage.height)
        guard tiles > 1 else { return ocrTimeout }
        return min(120, ocrTimeout + 20 * Double(tiles - 1))
    }

    /// 跑 OCR，到点没结果就返回 nil。
    ///
    /// 为什么不用 `withTaskGroup` 竞速：group 会**等所有子任务结束**才返回，
    /// 而 Vision 的 `perform` 是同步的、不响应取消 —— 超时那条路会一直卡在
    /// 等 OCR 跑完，等于没超时。所以这里让 OCR 跑在 group 之外，用一次性
    /// 闩保证「完成」和「超时」只有一方能唤醒 continuation。
    ///
    /// 代价：超时之后那次 OCR 仍在后台跑完（不写缓存、不更新状态），
    /// 只是没人在等它。这是能接受的 —— 总比界面永远转圈强。
    private static func recognizeWithTimeout(image: UIImage,
                                             hint: TranslationSourceHint,
                                             refine: Bool) async -> ComicOCR.Result? {
        let latch = OnceLatch()
        return await withCheckedContinuation { (continuation: CheckedContinuation<ComicOCR.Result?, Never>) in
            Task.detached(priority: .userInitiated) {
                let result = await ComicOCR.recognize(image: image, hint: hint, refine: refine)
                if latch.fire() {
                    continuation.resume(returning: result)
                } else {
                    diagAsync("translate", "ocr finished after timeout, discarded")
                }
            }
            let limit = timeout(for: image)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                if latch.fire() {
                    diagAsync("translate", "ocr timeout \(Int(limit))s")
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// 大模型这条路的错误自带人话（`LLMTranslateError.errorDescription`），直接用。
    private static func describeLLM(_ error: Error) -> String {
        if let llm = error as? LLMTranslateError {
            return llm.errorDescription ?? "大模型翻译失败"
        }
        return "大模型翻译失败：\(error.localizedDescription)"
    }
}

/// 谁先到算谁的小闩。OCR 的「完成」和「超时」是两条并行路径，
/// 只有第一个能唤醒 continuation，第二个直接作废。
private final class OnceLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}
