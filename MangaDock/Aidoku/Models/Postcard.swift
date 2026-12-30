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
