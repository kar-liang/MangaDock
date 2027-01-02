import Foundation

/// 目标语言。只走大模型翻译，这里列中日英韩四个方向。
enum TranslationTarget: String, CaseIterable, Identifiable {
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁体中文"
        case .english: return "English"
        case .japanese: return "日本語"
        case .korean: return "한국어"
        }
    }

    var language: Locale.Language { Locale.Language(identifier: rawValue) }
}

/// 原文语种提示。自动模式让 Vision 自己判断，指定模式在识别率上更稳。
enum TranslationSourceHint: String, CaseIterable, Identifiable {
    case auto, japanese, english, korean, chinese

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动识别"
        case .japanese: return "日文优先"
        case .english: return "英文优先"
        case .korean: return "韩文优先"
        case .chinese: return "中文优先"
        }
    }

    /// 送给 Vision 的识别语言列表，顺序有意义：靠前的优先。
    var visionLanguages: [String] {
        switch self {
        case .auto: return ["ja-JP", "ko-KR", "zh-Hans", "en-US"]
        case .japanese: return ["ja-JP", "en-US"]
        case .english: return ["en-US"]
        case .korean: return ["ko-KR", "en-US"]
        case .chinese: return ["zh-Hans", "zh-Hant", "en-US"]
        }
    }

    /// 二次精化（裁剪放大重识别）时用的单语言，自动模式下由主导语种决定。
    var forcedLanguage: String? {
        switch self {
        case .auto: return nil
        case .japanese: return "ja-JP"
        case .english: return "en-US"
        case .korean: return "ko-KR"
        case .chinese: return "zh-Hans"
        }
    }
}

/// 翻译相关的偏好，全部走 UserDefaults，和项目里其它设置一个路子。
/// 例外是 API Key —— 那个进 Keychain，不落 UserDefaults。
enum TranslationPrefs {
    /// 按部记忆的翻译开关：存开着翻译的 seriesKey 集合。
    /// 全局开关不要记忆（Yuan 2026-12-31 定）：换一部漫画默认关，
    /// 同一部再打开恢复它自己的开关。
    static let enabledSeriesKey = "mangadock.translate.enabledSeries"
    static let autoKey = "mangadock.translate.auto"
    static let targetKey = "mangadock.translate.target"
    static let sourceKey = "mangadock.translate.source"
    static let fontSizeKey = "mangadock.translate.fontSize"
    static let cardOpacityKey = "mangadock.translate.cardOpacity"
    static let refineKey = "mangadock.translate.refine"
    static let baseURLKey = "mangadock.translate.baseURL"
    static let modelKey = "mangadock.translate.model"
    static let prefetchKey = "mangadock.translate.prefetch"
    static let prefetchCountKey = "mangadock.translate.prefetchCount"

    /// Keychain 里的账号名。Key 本身不写进 UserDefaults、不写进任何日志。
    private static let apiKeyAccount = "translate.apiKey"

    static func isEnabled(seriesKey: String) -> Bool {
        let list = UserDefaults.standard.stringArray(forKey: enabledSeriesKey) ?? []
        return list.contains(seriesKey)
    }

    static func setEnabled(_ on: Bool, seriesKey: String) {
        var list = UserDefaults.standard.stringArray(forKey: enabledSeriesKey) ?? []
        if on {
            if !list.contains(seriesKey) { list.append(seriesKey) }
        } else {
            list.removeAll { $0 == seriesKey }
        }
        UserDefaults.standard.set(list, forKey: enabledSeriesKey)
    }

    /// 打开翻译后翻页自动翻下一页。默认开 —— 手动逐页点太累。
    static var autoTranslate: Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: autoKey) == nil { return true }
        return defaults.bool(forKey: autoKey)
    }

    static var target: TranslationTarget {
        let raw = UserDefaults.standard.string(forKey: targetKey) ?? ""
        return TranslationTarget(rawValue: raw) ?? .simplifiedChinese
    }

    /// 按部记忆的首选翻译语言（Yuan 2027-01-02 定）：阅读界面里选，
    /// 单本漫画单独设置，没选过的跟设置里的全局目标语言。
    static let targetBySeriesKey = "mangadock.translate.targetBySeries"

    static func target(forSeries seriesKey: String) -> TranslationTarget {
        let map = UserDefaults.standard.dictionary(forKey: targetBySeriesKey) as? [String: String] ?? [:]
        if let raw = map[seriesKey], let target = TranslationTarget(rawValue: raw) {
            return target
        }
        return target
    }

    static func setTarget(_ target: TranslationTarget, forSeries seriesKey: String) {
        var map = UserDefaults.standard.dictionary(forKey: targetBySeriesKey) as? [String: String] ?? [:]
        map[seriesKey] = target.rawValue
        UserDefaults.standard.set(map, forKey: targetBySeriesKey)
    }

    static var sourceHint: TranslationSourceHint {
        let raw = UserDefaults.standard.string(forKey: sourceKey) ?? ""
        return TranslationSourceHint(rawValue: raw) ?? .auto
    }

    /// 卡片基准字号（pt，@1x 画布上）。缩放时按比例补偿。
    static var fontSize: CGFloat {
        let stored = UserDefaults.standard.double(forKey: fontSizeKey)
        return stored > 0 ? CGFloat(stored) : 14
    }

    /// 译文卡片底色不透明度（0.2–1，默认 0.90）。调低能透出原图。
    static var cardOpacity: CGFloat {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: cardOpacityKey) == nil { return 0.90 }
        return min(1, max(0.2, CGFloat(defaults.double(forKey: cardOpacityKey))))
    }

    /// 是否对小字区域做裁剪放大二次识别。慢一些，但小气泡明显更准。
    static var refineSmallText: Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: refineKey) == nil { return true }
        return defaults.bool(forKey: refineKey)
    }

    // MARK: - 预载

    /// 预载翻译：当前页翻完，后台接着把后面几页也翻好。
    static var prefetchEnabled: Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: prefetchKey) == nil { return true }
        return defaults.bool(forKey: prefetchKey)
    }

    /// 预载几页。0 = 只翻当前页。上限 5 —— 再多等于整章预翻，
    /// token 和流量都吃不消，翻页反而不需要那么远的提前量。
    static var prefetchCount: Int {
        guard prefetchEnabled else { return 0 }
        let defaults = UserDefaults.standard
        if defaults.object(forKey: prefetchCountKey) == nil { return 2 }
        return max(0, min(defaults.integer(forKey: prefetchCountKey), 5))
    }

    // MARK: - 大模型接口（唯一引擎，Yuan 2026-12-31 定）

    static var llmBaseURL: String {
        UserDefaults.standard.string(forKey: baseURLKey) ?? ""
    }

    static var llmModel: String {
        UserDefaults.standard.string(forKey: modelKey) ?? ""
    }

    static var llmAPIKey: String {
        Keychain.load(account: apiKeyAccount) ?? ""
    }

    static func saveAPIKey(_ value: String) {
        Keychain.save(value.trimmingCharacters(in: .whitespacesAndNewlines),
                      account: apiKeyAccount)
    }

    static var llmConfig: LLMConfig {
        LLMConfig(baseURL: llmBaseURL, apiKey: llmAPIKey, model: llmModel)
    }

}
