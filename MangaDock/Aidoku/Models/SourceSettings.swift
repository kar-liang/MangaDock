import Foundation

// MARK: - settings.json 静态设置项（二期 P1）
//
// .aix 的 Payload/settings.json 是一个设置项数组，group/page
// 用 items 嵌套。宿主负责：① 解析并静态渲染；② 把声明的
// default 按类型注入 defaults（源 get 时按预期类型解码，
// 类型必须对齐）；③ 用户改动写回 defaults。
//
// 类型与 defaults 类型的对应（Aidoku 惯例）：
// - switch       -> Bool
// - text         -> String
// - select       -> String（values 里的选中值）
// - segment      -> Int（选中下标，源按 i32 读）
// - multi-select -> StringArray
// - stepper      -> default 是整数存 Int、小数存 Float
// - login/button/link/group/page 不注入默认值
//   （login 的 basic 流 P3 已接，见 SourceLogin；
//   web 登录 P5 已接，见 AidokuWebLoginRow）

/// settings.json 里 default 的原始 JSON 值。
enum AidokuJSONValue: Decodable, Equatable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case stringArray([String])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String].self) {
            self = .stringArray(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "不支持的 default 值类型")
        }
    }
}

struct AidokuSettingItem: Decodable, Identifiable {
    var type: String
    var key: String?
    var title: String?
    var subtitle: String?
    var footer: String?
    var defaultValue: AidokuJSONValue?
    var values: [String]?
    var titles: [String]?
    var items: [AidokuSettingItem]?
    var placeholder: String?
    var requires: String?
    var requiresFalse: String?
    var minimumValue: Double?
    var maximumValue: Double?
    var stepValue: Double?
    var url: String?
    /// login 项的登录方式："basic" / "web" 等；老源可能不写。
    var method: String?
    /// 变更后要发给源的通知名（handle_notification，P6）。
    /// 静态 settings.json 也可声明，动态设置解码时填入。
    var notification: String?
    /// 变更后要刷新的面（content/listings/settings/filters）。
    /// 本期只记录不驱动刷新，见 P6 清单。
    var refreshes: [String]?

    enum CodingKeys: String, CodingKey {
        case type, key, title, subtitle, footer
        case defaultValue = "default"
        case values, titles, items, placeholder
        case requires, requiresFalse
        case minimumValue, maximumValue, stepValue, url, method
        case notification, refreshes
    }

    /// 动态设置解码（P6）逐字段填充用的空壳初始化。
    init(type: String) {
        self.type = type
    }

    /// ForEach 身份：key 优先，没有 key 的容器用标题+类型。
    /// 同一层出现两个无 key 同标题容器会撞，settings.json
    /// 实际不会这样写；渲染层再叠下标兜底。
    var id: String {
        key ?? "\(type)|\(title ?? "")"
    }

    var isContainer: Bool {
        type == "group" || type == "page"
    }

    /// P3 只接 basic 登录：method 缺省按 basic 处理（老源的
    /// login 项不写 method），web/oauth 等明确声明的其他方式
    /// 不冒充 basic 表单；web 走 P5 网页登录行。
    var isBasicLogin: Bool {
        type == "login" && (method == nil || method == "basic")
    }

    /// web 登录（P5）：method 明确声明 "web"，设置页弹
    /// WebView 打开登录页（url 字段，缺省用源 baseURL），
    /// cookie 回传 handle_web_login。
    var isWebLogin: Bool {
        type == "login" && method == "web"
    }

    /// 递归摊平（含容器自身，注入默认值时只取带 key 的叶子）。
    static func flattened(_ items: [AidokuSettingItem]) -> [AidokuSettingItem] {
        var result: [AidokuSettingItem] = []
        for item in items {
            result.append(item)
            if let children = item.items {
                result.append(contentsOf: flattened(children))
            }
        }
        return result
    }

    /// 声明的 default 转成带类型的 defaults 值，类型按设置项
    /// 类型对齐（见文件头）。声明与类型对不上时返回 nil，
    /// 宁可不注入也不能注入错类型让源解码失败。
    var defaultDefaultsValue: AidokuDefaultsValue? {
        guard let defaultValue else {
            // select 没声明 default 时 Aidoku 取第一项
            if type == "select", let first = values?.first {
                return .string(first)
            }
            if type == "segment" {
                return .int(0)
            }
            if type == "multi-select" {
                return .stringArray([])
            }
            return nil
        }
        switch (type, defaultValue) {
        case ("switch", .bool(let value)):
            return .bool(value)
        case ("text", .string(let value)):
            return .string(value)
        case ("select", .string(let value)):
            return .string(value)
        case ("segment", .int(let value)):
            return Int32(exactly: value).map(AidokuDefaultsValue.int)
        case ("multi-select", .stringArray(let value)):
            return .stringArray(value)
        case ("editable-list", .stringArray(let value)):
            return .stringArray(value)
        case ("stepper", .int(let value)):
            return Int32(exactly: value).map(AidokuDefaultsValue.int)
        case ("stepper", .double(let value)):
            return .float(Float(value))
        default:
            return nil
        }
    }

    /// requires/requiresFalse 条件显隐：引用的键为真/假才显示。
    /// 键不存在按假处理（switch 默认关的常见写法）。
    func isVisible(defaults: AidokuHostDefaults) -> Bool {
        func truthy(_ key: String) -> Bool {
            switch defaults.value(forKey: key) {
            case .bool(let value): return value
            case .int(let value): return value != 0
            case .string(let value): return !value.isEmpty
            default: return false
            }
        }
        if let requires, !truthy(requires) { return false }
        if let requiresFalse, truthy(requiresFalse) { return false }
        return true
    }

    static func parse(_ data: Data) -> [AidokuSettingItem] {
        (try? JSONDecoder().decode([AidokuSettingItem].self, from: data)) ?? []
    }
}

extension AidokuSettingItem {
    /// 静态 settings.json 与动态 get_settings 合并（P6）：
    /// 动态项追加在静态之后；同 key 时动态覆盖静态
    /// （动态是源运行时给的，更贴近当前状态，如登录态相关项）。
    /// 无 key 的容器不参与去重，全部保留。
    static func merged(static staticItems: [AidokuSettingItem],
                       dynamic dynamicItems: [AidokuSettingItem])
        -> [AidokuSettingItem] {
        let dynamicKeys = Set(dynamicItems.compactMap(\.key))
        let kept = staticItems.filter { item in
            guard let key = item.key else { return true }
            return !dynamicKeys.contains(key)
        }
        return kept + dynamicItems
    }
}
