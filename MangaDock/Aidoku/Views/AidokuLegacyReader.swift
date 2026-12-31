import SwiftUI

/// 图源页源适配器：把图源的页图 URL 列表喂给老阅读器
/// （ReaderView/ReaderModel），缩放/翻页/预加载全用老那套。
final class AidokuComicSource: ComicPageSource {
    private let pages: [AidokuPage]
    private let runner: AidokuSourceRunner
    let pageCount: Int

    init(pages: [AidokuPage], runner: AidokuSourceRunner) {
        self.pages = pages
        self.runner = runner
        self.pageCount = pages.count
    }

    func pageData(at index: Int) async throws -> Data {
        guard pages.indices.contains(index) else {
            throw AidokuError.message("页面不存在")
        }
        switch pages[index].content {
        case .url(let urlString, let context):
            return try await runner.fetchImage(urlString: urlString,
                                               context: context)
        case .text:
            throw AidokuError.message("这一页是文字内容，暂不支持显示")
        case .image, .zip:
            throw AidokuError.message("这一页的格式暂不支持显示")
        }
    }
}

/// 图源阅读入口：组装章节列表与取页闭包，交给老阅读器。
struct AidokuLegacyReaderView: View {
    let source: InstalledAidokuSource
    let manga: AidokuManga
    let chapters: [AidokuChapter]
    let startIndex: Int
    let startPage: Int
    let runner: AidokuSourceRunner
    @ObservedObject var store: AidokuSourceStore

    var body: some View {
        let items = chapters.enumerated().map { index, chapter in
            WebDAVItem(
                url: URL(string: "aidoku://\(source.id)/\(index)")!,
                name: chapter.displayTitle,
                isDirectory: true,
                size: 0,
                modified: nil)
        }
        let context = AidokuReaderContext(
            items: items,
            startIndex: startIndex,
            startPage: startPage,
            seriesKey: "aidoku://\(source.id)/\(manga.key)",
            chapterIDs: chapters.map {
                "aidoku://\(source.id)/\(manga.key)/\($0.key)"
            },
            prepare: { [runner, manga, chapters, source] index in
                // 已下载章节本地优先，断网可读
                if let files = await AidokuDownloadStore.shared
                    .localPages(sourceID: source.id,
                                mangaKey: manga.key,
                                chapterKey: chapters[index].key) {
                    return AidokuLocalComicSource(files: files)
                }
                let pages = try await runner.pageList(
                    manga: manga, chapter: chapters[index])
                guard !pages.isEmpty else {
                    throw AidokuError.message("这一章没有页面")
                }
                return AidokuComicSource(pages: pages, runner: runner)
            },
            onProgress: { [store, source, manga, chapters] index, page in
                guard chapters.indices.contains(index) else { return }
                store.recordProgress(sourceID: source.id,
                                     manga: manga,
                                     chapter: chapters[index],
                                     page: page)
            })
        ReaderView(item: items[startIndex], aidoku: context)
    }
}
