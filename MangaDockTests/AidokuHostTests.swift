import XCTest
@testable import MangaDock

/// Aidoku 图源宿主的纯逻辑测试：Postcard 编解码、源列表/source.json
/// 解析、.aix 解包校验。ABI 细节与探针（probe.py）一致，
/// 这里把格式锁住，防止以后改宿主时悄悄漂移。
final class AidokuHostTests: XCTestCase {

    // MARK: Postcard 基础类型

    func testVarintAndZigzagRoundTrip() throws {
        var writer = PostcardWriter()
        writer.varint(0)
        writer.varint(127)
        writer.varint(128)
        writer.varint(300)
        writer.varint(UInt64.max)
        writer.zigzag(0)
        writer.zigzag(-1)
        writer.zigzag(1)
        writer.zigzag(-123456789)
        writer.zigzag(Int64.max)
        writer.zigzag(Int64.min)

        var reader = PostcardReader(writer.data)
        XCTAssertEqual(try reader.varint(), 0)
        XCTAssertEqual(try reader.varint(), 127)
        XCTAssertEqual(try reader.varint(), 128)
        XCTAssertEqual(try reader.varint(), 300)
        XCTAssertEqual(try reader.varint(), UInt64.max)
        XCTAssertEqual(try reader.zigzag(), 0)
        XCTAssertEqual(try reader.zigzag(), -1)
        XCTAssertEqual(try reader.zigzag(), 1)
        XCTAssertEqual(try reader.zigzag(), -123456789)
        XCTAssertEqual(try reader.zigzag(), Int64.max)
        XCTAssertEqual(try reader.zigzag(), Int64.min)
    }

    func testStringAndOptionalRoundTrip() throws {
        var writer = PostcardWriter()
        writer.string("包子漫畫")
        writer.string("")
        writer.optionalString(nil)
        writer.optionalString("https://www.webmota.com")
        writer.optionalStringList(["韩国", "热血"])
        writer.optionalStringList(nil)
        writer.boolean(true)
        writer.f32(192.5)

        var reader = PostcardReader(writer.data)
        XCTAssertEqual(try reader.string(), "包子漫畫")
        XCTAssertEqual(try reader.string(), "")
        XCTAssertNil(try reader.optionalString())
        XCTAssertEqual(try reader.optionalString(),
                       "https://www.webmota.com")
        XCTAssertEqual(try reader.optionalStringList(), ["韩国", "热血"])
        XCTAssertNil(try reader.optionalStringList())
        XCTAssertTrue(try reader.boolean())
        XCTAssertEqual(try reader.f32(), 192.5)
    }

    // MARK: 模型往返

    func testMangaWithChaptersRoundTrip() throws {
        var manga = AidokuManga(key: "jianzunguilai-bigalico",
                                title: "劍尊歸來")
        manga.cover = "https://static-tw.baozimh.com/cover/x.jpg"
        manga.authors = ["作者甲"]
        manga.description = "简介"
        manga.url = "https://www.webmota.com/comic/jianzunguilai-bigalico"
        manga.tags = ["韩国", "热血"]
        manga.status = 1
        manga.viewer = 4
        var chapter = AidokuChapter(key: "197")
        chapter.title = "第192话"
        chapter.chapterNumber = 192
        chapter.dateUploaded = 1_700_000_000
        manga.chapters = [chapter]

        var reader = PostcardReader(manga.postcardEncoded())
        let decoded = try AidokuManga.postcardDecoded(from: &reader)
        XCTAssertEqual(decoded, manga)
        XCTAssertEqual(reader.remaining, 0)
    }

    func testMangaEmptyOptionalsRoundTrip() throws {
        let manga = AidokuManga(key: "k", title: "t")
        var reader = PostcardReader(manga.postcardEncoded())
        let decoded = try AidokuManga.postcardDecoded(from: &reader)
        XCTAssertEqual(decoded, manga)
        XCTAssertNil(decoded.chapters)
    }

    func testChapterRoundTrip() throws {
        var chapter = AidokuChapter(key: "0")
        chapter.title = "序章"
        chapter.chapterNumber = 0.5
        chapter.volumeNumber = 1
        chapter.locked = true
        var reader = PostcardReader(chapter.postcardEncoded())
        let decoded = try AidokuChapter.postcardDecoded(from: &reader)
        XCTAssertEqual(decoded, chapter)
    }

    func testFilterValueEncoding() throws {
        // 包子漫画筛选：Select{id: "類型", value: "lianai"}，
        // variant 序号 3（探针验证的编码）
        let data = AidokuFilterValue.encodeList([
            .select(id: "類型", value: "lianai"),
            .multiSelect(id: "category", included: ["manhwa"], excluded: []),
            .range(id: "score", from: 1.5, to: nil),
        ])
        var reader = PostcardReader(data)
        XCTAssertEqual(try reader.varint(), 3) // 列表长度
        XCTAssertEqual(try reader.varint(), 3) // select variant
        XCTAssertEqual(try reader.string(), "類型")
        XCTAssertEqual(try reader.string(), "lianai")
        XCTAssertEqual(try reader.varint(), 4) // multiSelect variant
        XCTAssertEqual(try reader.string(), "category")
        XCTAssertEqual(try reader.stringList(), ["manhwa"])
        XCTAssertEqual(try reader.stringList(), [])
        XCTAssertEqual(try reader.varint(), 5) // range variant
        XCTAssertEqual(try reader.string(), "score")
        XCTAssertTrue(try reader.boolean())
        XCTAssertEqual(try reader.f32(), 1.5)
        XCTAssertFalse(try reader.boolean())
    }

    func testPageDecoding() throws {
        // 手工拼一个 Url 页：variant 0 + url + context none
        // + thumbnail none + hasDescription false + description none
        var writer = PostcardWriter()
        writer.varint(0)
        writer.string("https://s2.bzcdn.net/1.jpg")
        writer.appendByte(0)
        writer.optionalString(nil)
        writer.boolean(false)
        writer.optionalString(nil)

        var reader = PostcardReader(writer.data)
        let page = try AidokuPage.postcardDecoded(from: &reader)
        XCTAssertEqual(page.content,
                       .url("https://s2.bzcdn.net/1.jpg", nil))
        XCTAssertNil(page.thumbnail)
    }

    func testTruncatedDataThrows() {
        var reader = PostcardReader(Data([0x05, 0x61]))
        XCTAssertThrowsError(try reader.string())
    }

    // MARK: 详情合并

    func testMergeKeepsListFieldsWhenDetailsEmpty() {
        var list = AidokuManga(key: "k", title: "列表标题")
        list.cover = "https://example.com/cover.jpg"
        list.status = 1
        var details = AidokuManga(key: "k", title: "")
        details.authors = [""]
        details.description = ""
        details.tags = ["韩国"]
        details.chapters = [AidokuChapter(key: "1")]

        let merged = list.merged(withDetails: details)
        XCTAssertEqual(merged.title, "列表标题")
        XCTAssertEqual(merged.cover, "https://example.com/cover.jpg")
        XCTAssertEqual(merged.status, 1)
        XCTAssertNil(merged.authors)
        XCTAssertEqual(merged.tags, ["韩国"])
        XCTAssertEqual(merged.chapters?.count, 1)
    }

    // MARK: 源列表 / source.json 解析

    func testIndexParsingAndSupportGate() throws {
        let json = """
        {"name":"test","sources":[
          {"id":"zh.baozimanhua","name":"包子漫畫","version":7,
           "iconURL":"icons/zh.baozimanhua-v7.png",
           "downloadURL":"sources/zh.baozimanhua-v7.aix",
           "languages":["zh"],"contentRating":1,
           "baseURL":"https://www.webmota.com","minAppVersion":"0.7.1"},
          {"id":"zh.miwumh","name":"MIWU迷霧漫畫","version":3,
           "downloadURL":"sources/zh.miwumh-v3.aix",
           "minAppVersion":"0.9.0"}
        ]}
        """
        let index = try AidokuSourceIndex.parse(Data(json.utf8))
        XCTAssertEqual(index.sources.count, 2)
        let baozi = index.sources[0]
        XCTAssertTrue(baozi.isSupported)
        let listURL = URL(
            string: "https://aidoku-community.github.io/sources/index.min.json")!
        XCTAssertEqual(
            baozi.resolvedDownloadURL(listURL: listURL)?.absoluteString,
            "https://aidoku-community.github.io/sources/sources/zh.baozimanhua-v7.aix")
        XCTAssertEqual(
            baozi.resolvedIconURL(listURL: listURL)?.absoluteString,
            "https://aidoku-community.github.io/sources/icons/zh.baozimanhua-v7.png")
        XCTAssertFalse(index.sources[1].isSupported)
    }

    func testManifestParsing() throws {
        let json = """
        {"info":{"id":"zh.baozimanhua","name":"包子漫畫","version":7,
         "urls":["https://www.webmota.com"],"contentRating":1,
         "languages":["zh"],"minAppVersion":"0.7.1"},
         "config":{"allowsBaseUrlSelect":true}}
        """
        let manifest = try JSONDecoder().decode(
            AidokuSourceManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.info.id, "zh.baozimanhua")
        XCTAssertEqual(manifest.info.version, 7)
        XCTAssertEqual(manifest.config?.allowsBaseUrlSelect, true)
    }

    func testStaticFilterIDFallback() throws {
        let json = """
        [{"type":"select","title":"地區","options":["全部","國漫"],
          "ids":["all","cn"]},
         {"type":"select","id":"sort","title":"排序","options":["熱門"],
          "ids":["trending"]}]
        """
        let filters = try JSONDecoder().decode(
            [AidokuStaticFilter].self, from: Data(json.utf8))
        XCTAssertEqual(filters[0].filterID, "地區")
        XCTAssertEqual(filters[1].filterID, "sort")
    }

    func testVersionCompare() {
        XCTAssertTrue(AidokuVersionCompare.isAtMost("0.7.1", "0.7.99"))
        XCTAssertTrue(AidokuVersionCompare.isAtMost("0.7", "0.7.99"))
        XCTAssertFalse(AidokuVersionCompare.isAtMost("0.9.0", "0.7.99"))
        XCTAssertFalse(AidokuVersionCompare.isAtMost("1.0", "0.7.99"))
    }

    // MARK: .aix 解包

    /// 拼一个最小 ZIP（stored），与 ZipArchiveTests 同思路。
    private func makeZip(_ entries: [(String, Data)]) -> Data {
        var out = Data()
        var centrals: [(String, Data, Int)] = []
        func u16(_ value: UInt16) {
            out.append(UInt8(value & 0xFF))
            out.append(UInt8((value >> 8) & 0xFF))
        }
        func u32(_ value: UInt32) {
            for shift in [0, 8, 16, 24] {
                out.append(UInt8((value >> shift) & 0xFF))
            }
        }
        for (name, payload) in entries {
            centrals.append((name, payload, out.count))
            let nameData = Data(name.utf8)
            u32(0x04034b50); u16(20); u16(0); u16(0); u16(0); u16(0)
            u32(0); u32(UInt32(payload.count)); u32(UInt32(payload.count))
            u16(UInt16(nameData.count)); u16(0)
            out.append(nameData)
            out.append(payload)
        }
        let directoryOffset = out.count
        for (name, payload, offset) in centrals {
            let nameData = Data(name.utf8)
            u32(0x02014b50); u16(20); u16(20); u16(0); u16(0); u16(0)
            u16(0); u32(0)
            u32(UInt32(payload.count)); u32(UInt32(payload.count))
            u16(UInt16(nameData.count)); u16(0); u16(0); u16(0); u16(0)
            u32(0); u32(UInt32(offset))
            out.append(nameData)
        }
        let directorySize = out.count - directoryOffset
        u32(0x06054b50); u16(0); u16(0)
        u16(UInt16(entries.count)); u16(UInt16(entries.count))
        u32(UInt32(directorySize)); u32(UInt32(directoryOffset)); u16(0)
        return out
    }

    func testPackageExtract() throws {
        let manifest = """
        {"info":{"id":"zh.test","name":"测试源","version":1,
         "urls":["https://example.com"],"minAppVersion":"0.7.1"}}
        """
        let wasm = Data([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00])
        let aix = makeZip([
            ("Payload/source.json", Data(manifest.utf8)),
            ("Payload/main.wasm", wasm),
            ("Payload/icon.png", Data([0x89, 0x50])),
        ])
        let contents = try AidokuPackage.extract(
            from: aix, expectedID: "zh.test")
        XCTAssertEqual(contents.manifest.info.name, "测试源")
        XCTAssertEqual(contents.wasm, wasm)
        XCTAssertNotNil(contents.icon)
        XCTAssertNil(contents.filters)
    }

    func testPackageRejectsIDMismatch() {
        let manifest = """
        {"info":{"id":"zh.other","name":"x","version":1}}
        """
        let wasm = Data([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00])
        let aix = makeZip([
            ("Payload/source.json", Data(manifest.utf8)),
            ("Payload/main.wasm", wasm),
        ])
        XCTAssertThrowsError(
            try AidokuPackage.extract(from: aix, expectedID: "zh.test"))
    }

    func testPackageRejectsTraversal() {
        let manifest = """
        {"info":{"id":"zh.test","name":"x","version":1}}
        """
        let wasm = Data([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00])
        let aix = makeZip([
            ("Payload/source.json", Data(manifest.utf8)),
            ("Payload/main.wasm", wasm),
            ("../evil.txt", Data("x".utf8)),
        ])
        XCTAssertThrowsError(
            try AidokuPackage.extract(from: aix, expectedID: "zh.test"))
    }
}
