import Foundation

/// Per-comic preferences keyed by the comic's URL. Chapter order and AI
/// enhancement are remembered per comic instead of globally; the global
/// settings act as the default for comics never touched.
enum PerComicPrefs {
    private static func key(_ field: String, _ url: URL) -> String {
        "mangadock.percomic.\(field).\(url.absoluteString)"
    }

    // MARK: - Chapter order (true = descending)

    static func chapterOrderDescending(for url: URL) -> Bool {
        UserDefaults.standard.bool(forKey: key("order", url))
    }

    static func setChapterOrder(_ descending: Bool, for url: URL) {
        UserDefaults.standard.set(descending, forKey: key("order", url))
    }

    // MARK: - Enhance on/off（按部记忆，与翻译开关同一 seriesKey）

    private static func seriesPrefKey(_ field: String, _ seriesKey: String) -> String {
        "mangadock.percomic.\(field).\(seriesKey)"
    }

    static func enhanceEnabled(forSeries seriesKey: String, default defaultValue: Bool) -> Bool {
        if let v = UserDefaults.standard.object(forKey: seriesPrefKey("enhance", seriesKey)) as? Bool {
            return v
        }
        return defaultValue
    }

    static func setEnhance(_ on: Bool, forSeries seriesKey: String) {
        UserDefaults.standard.set(on, forKey: seriesPrefKey("enhance", seriesKey))
    }

    // MARK: - AI scale (2 or 4)

    static func aiScale(forSeries seriesKey: String, default defaultValue: Int) -> Int {
        let raw = UserDefaults.standard.integer(forKey: seriesPrefKey("scale", seriesKey))
        return (raw == 4 || raw == 2) ? raw : defaultValue
    }

    static func setAIScale(_ scale: Int, forSeries seriesKey: String) {
        UserDefaults.standard.set(scale, forKey: seriesPrefKey("scale", seriesKey))
    }
}
