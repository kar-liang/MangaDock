import Foundation

/// 章节与音频流的映射（3.7 的核心新逻辑，纯函数可测）。
///
/// ABS 的书有两种物理形态：
/// - 多文件书：一文件一章，章节起点与文件起点对齐；
/// - 单文件书：一条流 + 章节时间表，章节是时间区间。
/// 统一成：每章记下它落在第几条流（trackIndex）和整本时间轴上的
/// start/end。播放器时间 = 整本时间 − 该流的 startOffset。

struct ListenChapter: Codable, Equatable, Identifiable {
    var index: Int
    var title: String
    /// 整本时间轴上的起止（秒）
    var start: Double
    var end: Double
    /// 属于第几条音频流（audioTracks 数组下标）
    var trackIndex: Int

    var id: Int { index }
    var duration: Double { max(0, end - start) }
}

struct ListenTrackStream: Equatable {
    var index: Int
    var startOffset: Double
    var duration: Double
    var url: URL
    /// 本地缓存文件用的扩展名（按会话流的 MIME 推）
    var fileExtension: String = "mp3"

    var endOffset: Double { startOffset + duration }
}

enum ListenChapterMath {

    /// 由详情章节 + 播放会话的流表拼出引擎用的章节表。
    /// 无章节的书整本当一章；章节缺失 end 时用下一章 start 或总时长补。
    static func buildChapters(detailChapters: [ABSChapter],
                              tracks: [ABSPlaySession.AudioTrack],
                              totalDuration: Double,
                              bookTitle: String) -> [ListenChapter] {
        let sortedTracks = tracks.sorted { $0.index < $1.index }
        guard !detailChapters.isEmpty else {
            return [ListenChapter(index: 0, title: bookTitle,
                                  start: 0, end: totalDuration, trackIndex: 0)]
        }
        let sorted = detailChapters.sorted { $0.start < $1.start }
        return sorted.enumerated().map { offset, chapter in
            let end: Double
            if chapter.end > chapter.start {
                end = chapter.end
            } else if offset + 1 < sorted.count {
                end = sorted[offset + 1].start
            } else {
                end = totalDuration
            }
            return ListenChapter(
                index: offset,
                title: chapter.title,
                start: chapter.start,
                end: max(chapter.start, end),
                trackIndex: trackIndex(forGlobalTime: chapter.start, tracks: sortedTracks))
        }
    }

    /// 整本时间落在第几条流上。落点在流间缝隙时归到下一条流的开头；
    /// 超出末尾归最后一条。
    static func trackIndex(forGlobalTime time: Double,
                           tracks: [ABSPlaySession.AudioTrack]) -> Int {
        guard !tracks.isEmpty else { return 0 }
        for (position, track) in tracks.enumerated() {
            if time < track.startOffset + track.duration {
                return position
            }
        }
        return tracks.count - 1
    }

    /// 整本时间属于第几章。落在章节缝隙时归到下一章；超出末章归末章。
    static func chapterIndex(forGlobalTime time: Double,
                             chapters: [ListenChapter]) -> Int {
        guard !chapters.isEmpty else { return 0 }
        for chapter in chapters where time < chapter.end {
            return chapter.index
        }
        return chapters.count - 1
    }

    /// 播放器内时间 ↔ 整本时间换算。
    static func itemTime(global: Double, trackStartOffset: Double) -> Double {
        max(0, global - trackStartOffset)
    }

    static func globalTime(itemTime: Double, trackStartOffset: Double) -> Double {
        max(0, itemTime + trackStartOffset)
    }

    /// 章内进度（0...1）。章节时长为 0 时返回 0，避免除零。
    static func chapterProgress(global: Double, chapter: ListenChapter) -> Double {
        guard chapter.duration > 0 else { return 0 }
        return min(1, max(0, (global - chapter.start) / chapter.duration))
    }

    /// 「上一章」落点：章内已听超过阈值时回本章开头，否则去上一章开头；
    /// 已是第一章且在章头附近时回 0。
    static func previousTarget(global: Double, chapters: [ListenChapter],
                               restartThreshold: Double = 3) -> Double {
        guard !chapters.isEmpty else { return 0 }
        let current = chapterIndex(forGlobalTime: global, chapters: chapters)
        let chapter = chapters[current]
        if global - chapter.start > restartThreshold {
            return chapter.start
        }
        if current > 0 {
            return chapters[current - 1].start
        }
        return 0
    }

    /// 「下一章」落点：下一章开头；已是末章返回 nil。
    static func nextTarget(global: Double, chapters: [ListenChapter]) -> Double? {
        guard !chapters.isEmpty else { return nil }
        let current = chapterIndex(forGlobalTime: global, chapters: chapters)
        guard current + 1 < chapters.count else { return nil }
        return chapters[current + 1].start
    }
}
