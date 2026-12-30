import Foundation

// MARK: - Postcard 编解码
//
// Aidoku 宿主与图源之间传模型数据用 Postcard 二进制格式
// （aidoku-rs 用 postcard crate）。格式要点，探针已逐项验证：
// - 无符号整数：varint，7 位/字节小端，最高位是续位标记
// - 有符号整数：先 zigzag 再 varint
// - bool：单字节 0/1；f32：4 字节小端 IEEE754
// - String / Vec / Map：varint 长度 + 内容
// - Option：0 = none，1 = some + 内容
// - enum：varint variant 序号 + 内容

struct PostcardWriter {
    private(set) var data = Data()

    mutating func appendByte(_ byte: UInt8) { data.append(byte) }

    mutating func appendData(_ other: Data) { data.append(other) }

    mutating func varint(_ value: UInt64) {
        var remaining = value
        while true {
            let byte = UInt8(remaining & 0x7F)
            remaining >>= 7
            if remaining != 0 {
                data.append(byte | 0x80)
            } else {
                data.append(byte)
                return
            }
        }
    }

    mutating func zigzag(_ value: Int64) {
        // 与 postcard 的 zigzag 一致：(n << 1) ^ (n >> 63)
        let encoded = UInt64(bitPattern: (value << 1) ^ (value >> 63))
        varint(encoded)
    }

    mutating func boolean(_ value: Bool) {
        data.append(value ? 1 : 0)
    }

    mutating func f32(_ value: Float) {
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }

    mutating func string(_ value: String) {
        let bytes = Array(value.utf8)
        varint(UInt64(bytes.count))
        data.append(contentsOf: bytes)
    }

    mutating func optionalString(_ value: String?) {
        if let value {
            data.append(1)
            string(value)
        } else {
            data.append(0)
        }
    }

    mutating func optionalStringList(_ value: [String]?) {
        if let value {
            data.append(1)
            stringList(value)
        } else {
            data.append(0)
        }
    }

    mutating func stringList(_ value: [String]) {
        varint(UInt64(value.count))
        for item in value { string(item) }
    }
}

struct PostcardReader {
    let data: Data
    private(set) var offset = 0

    init(_ data: Data) {
        self.data = data
    }

    var remaining: Int { data.count - offset }

    mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard offset < data.count else {
                throw AidokuError.message("图源返回数据不完整（varint 越界）")
            }
            let byte = data[offset]
            offset += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            guard shift < 64 else {
                throw AidokuError.message("图源返回数据损坏（varint 过长）")
            }
        }
    }

    mutating func zigzag() throws -> Int64 {
        let value = try varint()
        return Int64(bitPattern: (value >> 1) ^ (0 &- (value & 1)))
    }

    mutating func boolean() throws -> Bool {
        guard offset < data.count else {
            throw AidokuError.message("图源返回数据不完整（bool 越界）")
        }
        let byte = data[offset]
        offset += 1
        return byte != 0
    }

    mutating func f32() throws -> Float {
        guard offset + 4 <= data.count else {
            throw AidokuError.message("图源返回数据不完整（f32 越界）")
        }
        var bits: UInt32 = 0
        for i in 0..<4 {
            bits |= UInt32(data[offset + i]) << (8 * i)
        }
        offset += 4
        return Float(bitPattern: bits)
    }

    /// f64：8 字节小端 IEEE754（动态设置 stepper 的数值字段）。
    mutating func f64() throws -> Double {
        guard offset + 8 <= data.count else {
            throw AidokuError.message("图源返回数据不完整（f64 越界）")
        }
        var bits: UInt64 = 0
        for i in 0..<8 {
            bits |= UInt64(data[offset + i]) << (8 * i)
        }
        offset += 8
        return Double(bitPattern: bits)
    }

    mutating func string() throws -> String {
        let length = try varint()
        guard length <= UInt64(remaining) else {
            throw AidokuError.message("图源返回数据不完整（string 越界）")
        }
        let start = data.startIndex + offset
        let slice = data[start..<(start + Int(length))]
        offset += Int(length)
        return String(decoding: slice, as: UTF8.self)
    }

    mutating func optionalString() throws -> String? {
        if try boolean() { return try string() }
        return nil
    }

    mutating func optionalStringList() throws -> [String]? {
        if try boolean() { return try stringList() }
        return nil
    }

    mutating func stringList() throws -> [String] {
        let count = try varint()
        // 防御：第三方源返回天文数字的 count 时不要预分配/死循环，
        // 每条字符串至少占 1 字节长度，count 不可能超过剩余字节。
        guard count <= UInt64(remaining) else {
            throw AidokuError.message("图源返回数据损坏（列表长度异常）")
        }
        var result: [String] = []
        result.reserveCapacity(Int(count))
        for _ in 0..<count {
            result.append(try string())
        }
        return result
    }
}

// MARK: - 模型编解码（字段顺序照 aidoku-rs 结构体定义）

extension AidokuManga {
    func postcardEncoded() -> Data {
        var writer = PostcardWriter()
        writer.string(key)
        writer.string(title)
        writer.optionalString(cover)
        writer.optionalStringList(artists)
        writer.optionalStringList(authors)
        writer.optionalString(description)
        writer.optionalString(url)
        writer.optionalStringList(tags)
        writer.varint(UInt64(status))
        writer.varint(UInt64(contentRating))
        writer.varint(UInt64(viewer))
        writer.varint(UInt64(updateStrategy))
        if let nextUpdateTime {
            writer.appendByte(1)
            writer.zigzag(nextUpdateTime)
        } else {
            writer.appendByte(0)
        }
        if let chapters {
            writer.appendByte(1)
            writer.varint(UInt64(chapters.count))
            for chapter in chapters {
                writer.appendData(chapter.postcardEncoded())
            }
        } else {
            writer.appendByte(0)
        }
        return writer.data
    }

    static func postcardDecoded(from reader: inout PostcardReader) throws -> AidokuManga {
        var manga = AidokuManga(key: try reader.string(),
                                title: try reader.string())
        manga.cover = try reader.optionalString()
        manga.artists = try reader.optionalStringList()
        manga.authors = try reader.optionalStringList()
        manga.description = try reader.optionalString()
        manga.url = try reader.optionalString()
        manga.tags = try reader.optionalStringList()
        manga.status = Int(try reader.varint())
        manga.contentRating = Int(try reader.varint())
        manga.viewer = Int(try reader.varint())
        manga.updateStrategy = Int(try reader.varint())
        if try reader.boolean() {
            manga.nextUpdateTime = try reader.zigzag()
        }
        if try reader.boolean() {
            let count = try reader.varint()
            guard count <= UInt64(reader.remaining) else {
                throw AidokuError.message("图源返回数据损坏（章节数异常）")
            }
            var chapters: [AidokuChapter] = []
            chapters.reserveCapacity(Int(count))
            for _ in 0..<count {
                chapters.append(try AidokuChapter.postcardDecoded(from: &reader))
            }
            manga.chapters = chapters
        }
        return manga
    }
}

extension AidokuChapter {
    func postcardEncoded() -> Data {
        var writer = PostcardWriter()
        writer.string(key)
        writer.optionalString(title)
        if let chapterNumber {
            writer.appendByte(1)
            writer.f32(chapterNumber)
        } else {
            writer.appendByte(0)
        }
        if let volumeNumber {
            writer.appendByte(1)
            writer.f32(volumeNumber)
        } else {
            writer.appendByte(0)
        }
        if let dateUploaded {
            writer.appendByte(1)
            writer.zigzag(dateUploaded)
        } else {
            writer.appendByte(0)
        }
        writer.optionalStringList(scanlators)
        writer.optionalString(url)
        writer.optionalString(language)
        writer.optionalString(thumbnail)
        writer.boolean(locked)
        return writer.data
    }

    static func postcardDecoded(from reader: inout PostcardReader) throws -> AidokuChapter {
        var chapter = AidokuChapter(key: try reader.string())
        chapter.title = try reader.optionalString()
        if try reader.boolean() { chapter.chapterNumber = try reader.f32() }
        if try reader.boolean() { chapter.volumeNumber = try reader.f32() }
        if try reader.boolean() { chapter.dateUploaded = try reader.zigzag() }
        chapter.scanlators = try reader.optionalStringList()
        chapter.url = try reader.optionalString()
        chapter.language = try reader.optionalString()
        chapter.thumbnail = try reader.optionalString()
        chapter.locked = try reader.boolean()
        return chapter
    }
}

extension AidokuPage {
    static func postcardDecoded(from reader: inout PostcardReader) throws -> AidokuPage {
        let variant = try reader.varint()
        let content: AidokuPageContent
        switch variant {
        case 0:
            let url = try reader.string()
            var context: [String: String]?
            if try reader.boolean() {
                let count = try reader.varint()
                guard count <= UInt64(reader.remaining) else {
                    throw AidokuError.message("图源返回数据损坏（context 长度异常）")
                }
                var map: [String: String] = [:]
                for _ in 0..<count {
                    let key = try reader.string()
                    map[key] = try reader.string()
                }
                context = map
            }
            content = .url(url, context)
        case 1:
            content = .text(try reader.string())
        case 2:
            // ImageRef 的序列化就是一个 i32 descriptor（zigzag 编码）
            content = .image(Int32(try reader.zigzag()))
        case 3:
            let url = try reader.string()
            let path = try reader.string()
            content = .zip(url, path)
        default:
            throw AidokuError.message("图源返回了未知的页面类型（\(variant)）")
        }
        var page = AidokuPage(content: content)
        page.thumbnail = try reader.optionalString()
        page.hasDescription = try reader.boolean()
        page.description = try reader.optionalString()
        return page
    }
}

extension AidokuFilterValue {
    func encode(into writer: inout PostcardWriter) {
        switch self {
        case .text(let id, let value):
            writer.varint(0)
            writer.string(id)
            writer.string(value)
        case .sort(let id, let index, let ascending):
            writer.varint(1)
            writer.string(id)
            writer.zigzag(Int64(index))
            writer.boolean(ascending)
        case .check(let id, let value):
            writer.varint(2)
            writer.string(id)
            writer.zigzag(Int64(value))
        case .select(let id, let value):
            writer.varint(3)
            writer.string(id)
            writer.string(value)
        case .multiSelect(let id, let included, let excluded):
            writer.varint(4)
            writer.string(id)
            writer.stringList(included)
            writer.stringList(excluded)
        case .range(let id, let from, let to):
            writer.varint(5)
            writer.string(id)
            if let from {
                writer.appendByte(1)
                writer.f32(from)
            } else {
                writer.appendByte(0)
            }
            if let to {
                writer.appendByte(1)
                writer.f32(to)
            } else {
                writer.appendByte(0)
            }
        }
    }

    static func encodeList(_ filters: [AidokuFilterValue]) -> Data {
        var writer = PostcardWriter()
        writer.varint(UInt64(filters.count))
        for filter in filters {
            filter.encode(into: &writer)
        }
        return writer.data
    }
}

// MARK: - P6：Listing / Home / DeepLink / 动态设置解码
//
// 字段顺序照 aidoku-rs structs/home.rs、setting.rs、
// source.rs。Setting 是手工 Serialize：先 type 字符串，
// 再 key/title/notification/requires/requires_false/refreshes，
// 最后 value 的 enum variant + 字段。DeepLinkResult 同理是
// 三个 Option 字段，不是 variant 编码。

extension AidokuListing {
    func postcardEncoded() -> Data {
        var writer = PostcardWriter()
        writer.string(id)
        writer.string(name)
        writer.varint(UInt64(kind))
        return writer.data
    }

    static func postcardDecoded(
        from reader: inout PostcardReader) throws -> AidokuListing {
        AidokuListing(id: try reader.string(),
                      name: try reader.string(),
                      kind: Int(try reader.varint()))
    }

    static func optionalDecoded(
        from reader: inout PostcardReader) throws -> AidokuListing? {
        if try reader.boolean() {
            return try postcardDecoded(from: &reader)
        }
        return nil
    }
}

extension AidokuHomeLink {
    static func postcardDecoded(
        from reader: inout PostcardReader) throws -> AidokuHomeLink {
        var link = AidokuHomeLink(title: try reader.string())
        link.subtitle = try reader.optionalString()
        link.imageURL = try reader.optionalString()
        if try reader.boolean() {
            let variant = try reader.varint()
            switch variant {
            case 0:
                link.value = .url(try reader.string())
            case 1:
                link.value = .listing(
                    try AidokuListing.postcardDecoded(from: &reader))
            case 2:
                link.value = .manga(
                    try AidokuManga.postcardDecoded(from: &reader))
            default:
                throw AidokuError.message(
                    "图源返回了未知的链接类型（\(variant)）")
            }
        }
        return link
    }

    static func listDecoded(
        from reader: inout PostcardReader) throws -> [AidokuHomeLink] {
        let count = try reader.varint()
        guard count <= UInt64(reader.remaining) else {
            throw AidokuError.message("图源返回数据损坏（链接数异常）")
        }
        var links: [AidokuHomeLink] = []
        links.reserveCapacity(Int(count))
        for _ in 0..<count {
            links.append(try postcardDecoded(from: &reader))
        }
        return links
    }
}

extension AidokuHomeLayout {
    static func postcardDecoded(
        from reader: inout PostcardReader) throws -> AidokuHomeLayout {
        let count = try reader.varint()
        guard count <= UInt64(reader.remaining) else {
            throw AidokuError.message("图源返回数据损坏（首页组件数异常）")
        }
        var components: [AidokuHomeComponent] = []
        components.reserveCapacity(Int(count))
        for _ in 0..<count {
            components.append(
                try AidokuHomeComponent.postcardDecoded(from: &reader))
        }
        return AidokuHomeLayout(components: components)
    }
}

extension AidokuHomeComponent {
    static func postcardDecoded(
        from reader: inout PostcardReader) throws -> AidokuHomeComponent {
        let title = try reader.optionalString()
        let subtitle = try reader.optionalString()
        let variant = try reader.varint()
        let value: AidokuHomeComponentValue
        switch variant {
        case 0:
            let links = try AidokuHomeLink.listDecoded(from: &reader)
            value = .imageScroller(
                links: links,
                autoScrollInterval: try reader.optionalF32(),
                width: try reader.optionalI32(),
                height: try reader.optionalI32())
        case 1:
            let count = try reader.varint()
            guard count <= UInt64(reader.remaining) else {
                throw AidokuError.message("图源返回数据损坏（条目数异常）")
            }
            var entries: [AidokuManga] = []
            entries.reserveCapacity(Int(count))
            for _ in 0..<count {
                entries.append(try AidokuManga.postcardDecoded(from: &reader))
            }
            value = .bigScroller(
                entries: entries,
                autoScrollInterval: try reader.optionalF32())
        case 2:
            value = .scroller(
                entries: try AidokuHomeLink.listDecoded(from: &reader),
                listing: try AidokuListing.optionalDecoded(from: &reader))
        case 3:
            let ranking = try reader.boolean()
            let pageSize = try reader.optionalI32()
            value = .mangaList(
                ranking: ranking, pageSize: pageSize,
                entries: try AidokuHomeLink.listDecoded(from: &reader),
                listing: try AidokuListing.optionalDecoded(from: &reader))
        case 4:
            let pageSize = try reader.optionalI32()
            let count = try reader.varint()
            guard count <= UInt64(reader.remaining) else {
                throw AidokuError.message("图源返回数据损坏（条目数异常）")
            }
            var entries: [AidokuMangaWithChapter] = []
            entries.reserveCapacity(Int(count))
            for _ in 0..<count {
                entries.append(AidokuMangaWithChapter(
                    manga: try AidokuManga.postcardDecoded(from: &reader),
                    chapter: try AidokuChapter.postcardDecoded(from: &reader)))
            }
            value = .mangaChapterList(
                pageSize: pageSize, entries: entries,
                listing: try AidokuListing.optionalDecoded(from: &reader))
        case 5:
            let count = try reader.varint()
            guard count <= UInt64(reader.remaining) else {
                throw AidokuError.message("图源返回数据损坏（筛选数异常）")
            }
            var items: [AidokuFilterItem] = []
            items.reserveCapacity(Int(count))
            for _ in 0..<count {
                let itemTitle = try reader.string()
                var values: [AidokuFilterValue]?
                if try reader.boolean() {
                    values = try AidokuFilterValue.listDecoded(from: &reader)
                }
                items.append(AidokuFilterItem(title: itemTitle,
                                              values: values))
            }
            value = .filters(items)
        case 6:
            value = .links(try AidokuHomeLink.listDecoded(from: &reader))
        default:
            throw AidokuError.message(
                "图源返回了未知的首页组件类型（\(variant)）")
        }
        return AidokuHomeComponent(title: title, subtitle: subtitle,
                                   value: value)
    }
}

extension AidokuFilterValue {
    /// FilterValue 的解码（首页 filters 组件用），variant 顺序
    /// 与编码侧一致：text=0 sort=1 check=2 select=3
    /// multiSelect=4 range=5。
    static func postcardDecoded(
        from reader: inout PostcardReader) throws -> AidokuFilterValue {
        let variant = try reader.varint()
        switch variant {
        case 0:
            return .text(id: try reader.string(),
                         value: try reader.string())
        case 1:
            return .sort(id: try reader.string(),
                         index: Int32(try reader.zigzag()),
                         ascending: try reader.boolean())
        case 2:
            return .check(id: try reader.string(),
                          value: Int32(try reader.zigzag()))
        case 3:
            return .select(id: try reader.string(),
                           value: try reader.string())
        case 4:
            let id = try reader.string()
            let included = try reader.stringList()
            let excluded = try reader.stringList()
            return .multiSelect(id: id, included: included,
                                excluded: excluded)
        case 5:
            let id = try reader.string()
            let from = try reader.optionalF32()
            let to = try reader.optionalF32()
            return .range(id: id, from: from, to: to)
        default:
            throw AidokuError.message(
                "图源返回了未知的筛选值类型（\(variant)）")
        }
    }

    static func listDecoded(
        from reader: inout PostcardReader) throws -> [AidokuFilterValue] {
        let count = try reader.varint()
        guard count <= UInt64(reader.remaining) else {
            throw AidokuError.message("图源返回数据损坏（筛选值数异常）")
        }
        var values: [AidokuFilterValue] = []
        values.reserveCapacity(Int(count))
        for _ in 0..<count {
            values.append(try postcardDecoded(from: &reader))
        }
        return values
    }
}

extension AidokuDeepLinkResult {
    /// 三个 Option 字段：manga_key / chapter_key / listing。
    /// 全空 = 源不处理这个链接，返回 nil。
    static func postcardDecoded(
        from reader: inout PostcardReader) throws -> AidokuDeepLinkResult? {
        let mangaKey = try reader.optionalString()
        let chapterKey = try reader.optionalString()
        let listing = try AidokuListing.optionalDecoded(from: &reader)
        if let mangaKey, let chapterKey {
            return .chapter(mangaKey: mangaKey, key: chapterKey)
        }
        if let mangaKey {
            return .manga(key: mangaKey)
        }
        if let listing {
            return .listing(listing)
        }
        return nil
    }
}

extension PostcardReader {
    mutating func optionalF32() throws -> Float? {
        if try boolean() { return try f32() }
        return nil
    }

    mutating func optionalI32() throws -> Int32? {
        if try boolean() { return Int32(try zigzag()) }
        return nil
    }

    mutating func optionalBool() throws -> Bool? {
        if try boolean() { return try boolean() }
        return nil
    }

    mutating func optionalF64() throws -> Double? {
        if try boolean() { return try f64() }
        return nil
    }
}

extension AidokuSettingItem {
    /// get_settings 返回 Vec<Setting> 的解码，映射到静态
    /// settings.json 同一个模型复用渲染与 defaults 写回。
    /// picker 映射成 select 渲染；stepper 的 f64 默认值
    /// 整数存 Int、小数存 Double，与静态注入类型对齐。
    static func dynamicListDecoded(
        from reader: inout PostcardReader) throws -> [AidokuSettingItem] {
        try dynamicListDecoded(from: &reader, depth: 0)
    }

    private static func dynamicListDecoded(
        from reader: inout PostcardReader,
        depth: Int) throws -> [AidokuSettingItem] {
        guard depth <= 8 else {
            throw AidokuError.message("图源返回数据损坏（设置嵌套过深）")
        }
        let count = try reader.varint()
        guard count <= UInt64(reader.remaining) else {
            throw AidokuError.message("图源返回数据损坏（设置项数异常）")
        }
        var items: [AidokuSettingItem] = []
        items.reserveCapacity(Int(count))
        for _ in 0..<count {
            items.append(try dynamicDecoded(from: &reader, depth: depth))
        }
        return items
    }

    private static func dynamicDecoded(
        from reader: inout PostcardReader,
        depth: Int) throws -> AidokuSettingItem {
        var item = AidokuSettingItem(type: try reader.string())
        item.key = try reader.string()
        item.title = try reader.string()
        item.notification = try reader.optionalString()
        item.requires = try reader.optionalString()
        item.requiresFalse = try reader.optionalString()
        item.refreshes = try reader.optionalStringList()
        let variant = try reader.varint()
        switch variant {
        case 0:
            // group: footer, items
            item.footer = try reader.optionalString()
            item.items = try dynamicListDecoded(
                from: &reader, depth: depth + 1)
        case 1:
            // select: values, titles, auth_to_open, default
            item.values = try reader.stringList()
            item.titles = try reader.optionalStringList()
            _ = try reader.optionalBool()
            if let value = try reader.optionalString() {
                item.defaultValue = .string(value)
            }
        case 2:
            // multi-select: values, titles, auth_to_open, default
            item.values = try reader.stringList()
            item.titles = try reader.optionalStringList()
            _ = try reader.optionalBool()
            if let value = try reader.optionalStringList() {
                item.defaultValue = .stringArray(value)
            }
        case 3:
            // switch(toggle): subtitle, auth_to_disable, default
            item.subtitle = try reader.optionalString()
            _ = try reader.optionalBool()
            item.defaultValue = .bool(try reader.boolean())
        case 4:
            // stepper: minimum, maximum, step, default（f64）
            item.minimumValue = try reader.f64()
            item.maximumValue = try reader.f64()
            item.stepValue = try reader.optionalF64()
            if let value = try reader.optionalF64() {
                if value == value.rounded(),
                   let intValue = Int(exactly: value) {
                    item.defaultValue = .int(intValue)
                } else {
                    item.defaultValue = .double(value)
                }
            }
        case 5:
            // segment: options, default index
            item.values = try reader.stringList()
            if let value = try reader.optionalI32() {
                item.defaultValue = .int(Int(value))
            }
        case 6:
            // text: placeholder, autocapitalization, autocorrection
            // disabled, keyboard, return key, secure, default
            item.placeholder = try reader.optionalString()
            _ = try reader.optionalI32()
            _ = try reader.optionalBool()
            _ = try reader.optionalI32()
            _ = try reader.optionalI32()
            _ = try reader.optionalBool()
            if let value = try reader.optionalString() {
                item.defaultValue = .string(value)
            }
        case 7:
            // button: 无字段
            break
        case 8:
            // link: url, external
            item.url = try reader.string()
            _ = try reader.optionalBool()
        case 9:
            // login: method, url, url_key, logout_title, pkce,
            // token_url, callback_scheme, use_email,
            // local_storage_keys, clear_cookies_on_log_out
            item.method = try reader.string()
            item.url = try reader.optionalString()
            _ = try reader.optionalString()
            _ = try reader.optionalString()
            _ = try reader.boolean()
            _ = try reader.optionalString()
            _ = try reader.optionalString()
            _ = try reader.boolean()
            _ = try reader.optionalStringList()
            _ = try reader.boolean()
        case 10:
            // page: items, inline_title, auth_to_open, icon, info
            item.items = try dynamicListDecoded(
                from: &reader, depth: depth + 1)
            _ = try reader.optionalBool()
            _ = try reader.optionalBool()
            if try reader.boolean() {
                // PageIcon 手工序列化：type 字符串 + 字段
                let iconType = try reader.string()
                if iconType == "system" {
                    _ = try reader.string()
                    _ = try reader.string()
                    _ = try reader.optionalI32()
                } else {
                    _ = try reader.string()
                }
            }
            item.subtitle = try reader.optionalString()
        case 11:
            // editable-list: line_limit, inline, placeholder, default
            _ = try reader.optionalI32()
            _ = try reader.boolean()
            item.placeholder = try reader.optionalString()
            if let value = try reader.optionalStringList() {
                item.defaultValue = .stringArray(value)
            }
        case 12:
            // picker: values, titles, default；按 select 渲染
            item.type = "select"
            item.values = try reader.stringList()
            item.titles = try reader.optionalStringList()
            if let value = try reader.optionalString() {
                item.defaultValue = .string(value)
            }
        default:
            throw AidokuError.message(
                "图源返回了未知的设置类型（\(variant)）")
        }
        return item
    }
}
