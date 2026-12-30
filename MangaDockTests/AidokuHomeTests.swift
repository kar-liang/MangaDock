import XCTest
@testable import MangaDock

/// 二期 P6：home / 动态设置 / deep link / listing 的
/// postcard 解码纯逻辑。字段顺序照 aidoku-rs structs
/// home.rs / setting.rs / source.rs 手工拼字节验证，
/// 真源返回只能真机验，这里不碰 WASM。
final class AidokuHomeTests: XCTestCase {

    // MARK: Listing 编码 golden

    func testListingEncodeGolden() {
        // id="hot" name="热门" kind=1
        let listing = AidokuListing(id: "hot", name: "热门", kind: 1)
        let expected: [UInt8] = [3, 0x68, 0x6F, 0x74,
                                 6, 0xE7, 0x83, 0xAD,
                                 0xE9, 0x97, 0xA8, 1]
        XCTAssertEqual([UInt8](listing.postcardEncoded()), expected)
    }

    func testListingDecodeRoundTrip() throws {
        let listing = AidokuListing(id: "latest", name: "最新", kind: 0)
        var reader = PostcardReader(listing.postcardEncoded())
        XCTAssertEqual(try AidokuListing.postcardDecoded(from: &reader),
                       listing)
    }

    // MARK: Home 解码

    func testHomeScrollerDecode() throws {
        var writer = PostcardWriter()
        writer.varint(1) // 一个组件
        writer.optionalString("推荐")
        writer.optionalString(nil)
        writer.varint(2) // scroller
        writer.varint(1) // 一条链接
        writer.string("某漫画")
        writer.optionalString("作者甲")
        writer.optionalString("https://example.com/c.jpg")
        writer.appendByte(1) // value some
        writer.varint(0) // url
        writer.string("https://example.com/m/1")
        writer.appendByte(1) // listing some
        writer.string("hot")
        writer.string("热门")
        writer.varint(0)
        var reader = PostcardReader(writer.data)
        let layout = try AidokuHomeLayout.postcardDecoded(from: &reader)
        XCTAssertEqual(layout.components.count, 1)
        XCTAssertEqual(layout.components[0].title, "推荐")
        guard case .scroller(let entries, let listing) =
                layout.components[0].value else {
            return XCTFail("应为 scroller")
        }
        XCTAssertEqual(entries.first?.title, "某漫画")
        XCTAssertEqual(entries.first?.value,
                       .url("https://example.com/m/1"))
        XCTAssertEqual(listing?.id, "hot")
    }

    func testHomeMangaListAndFiltersDecode() throws {
        var writer = PostcardWriter()
        writer.varint(2)
        // 组件一 mangaList: ranking, pageSize, entries, listing
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.varint(3)
        writer.boolean(true)
        writer.appendByte(1)
        writer.zigzag(10)
        writer.varint(0)
        writer.appendByte(0)
        // 组件二 filters: 一项带 select 筛选值
        writer.optionalString("分类")
        writer.optionalString(nil)
        writer.varint(5)
        writer.varint(1)
        writer.string("热血")
        writer.appendByte(1)
        writer.varint(1)
        writer.varint(3) // select
        writer.string("genre")
        writer.string("hot-blood")
        var reader = PostcardReader(writer.data)
        let layout = try AidokuHomeLayout.postcardDecoded(from: &reader)
        guard case .mangaList(let ranking, let pageSize, _, _) =
                layout.components[0].value else {
            return XCTFail("应为 mangaList")
        }
        XCTAssertTrue(ranking)
        XCTAssertEqual(pageSize, 10)
        guard case .filters(let items) = layout.components[1].value else {
            return XCTFail("应为 filters")
        }
        XCTAssertEqual(items.first?.values,
                       [.select(id: "genre", value: "hot-blood")])
    }

    func testHomeUnknownVariantThrows() {
        var writer = PostcardWriter()
        writer.varint(1)
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.varint(99)
        var reader = PostcardReader(writer.data)
        XCTAssertThrowsError(
            try AidokuHomeLayout.postcardDecoded(from: &reader))
    }

    // MARK: DeepLink 解码（三 Option 字段布局）

    func testDeepLinkMangaDecode() throws {
        var writer = PostcardWriter()
        writer.optionalString("manga-1")
        writer.optionalString(nil)
        writer.appendByte(0)
        var reader = PostcardReader(writer.data)
        XCTAssertEqual(
            try AidokuDeepLinkResult.postcardDecoded(from: &reader),
            .manga(key: "manga-1"))
    }

    func testDeepLinkChapterDecode() throws {
        var writer = PostcardWriter()
        writer.optionalString("manga-1")
        writer.optionalString("chapter-9")
        writer.appendByte(0)
        var reader = PostcardReader(writer.data)
        XCTAssertEqual(
            try AidokuDeepLinkResult.postcardDecoded(from: &reader),
            .chapter(mangaKey: "manga-1", key: "chapter-9"))
    }

    func testDeepLinkListingAndEmptyDecode() throws {
        var writer = PostcardWriter()
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.appendByte(1)
        writer.string("hot")
        writer.string("热门")
        writer.varint(1)
        var reader = PostcardReader(writer.data)
        XCTAssertEqual(
            try AidokuDeepLinkResult.postcardDecoded(from: &reader),
            .listing(AidokuListing(id: "hot", name: "热门", kind: 1)))

        var empty = PostcardWriter()
        empty.optionalString(nil)
        empty.optionalString(nil)
        empty.appendByte(0)
        var emptyReader = PostcardReader(empty.data)
        XCTAssertNil(
            try AidokuDeepLinkResult.postcardDecoded(from: &emptyReader))
    }

    // MARK: 动态设置解码

    func testDynamicToggleAndStepperDecode() throws {
        var writer = PostcardWriter()
        writer.varint(2)
        // switch: type/key/title/notification/requires/
        // requiresFalse/refreshes + variant 3 + subtitle/
        // authToDisable/default
        writer.string("switch")
        writer.string("useRelay")
        writer.string("使用中转")
        writer.optionalString("relayChanged")
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.optionalStringList(["content"])
        writer.varint(3)
        writer.optionalString("说明")
        writer.appendByte(0)
        writer.boolean(true)
        // stepper: variant 4 + min/max/step/default f64
        writer.string("stepper")
        writer.string("pageSize")
        writer.string("每页数量")
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.optionalStringList(nil)
        writer.varint(4)
        writer.appendData(Self.f64Data(0))
        writer.appendData(Self.f64Data(100))
        writer.appendByte(1)
        writer.appendData(Self.f64Data(5))
        writer.appendByte(1)
        writer.appendData(Self.f64Data(20))
        var reader = PostcardReader(writer.data)
        let items = try AidokuSettingItem.dynamicListDecoded(from: &reader)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].type, "switch")
        XCTAssertEqual(items[0].notification, "relayChanged")
        XCTAssertEqual(items[0].refreshes, ["content"])
        XCTAssertEqual(items[0].defaultValue, .bool(true))
        XCTAssertEqual(items[1].minimumValue, 0)
        XCTAssertEqual(items[1].maximumValue, 100)
        XCTAssertEqual(items[1].stepValue, 5)
        // 整数 f64 默认值存 Int，与静态注入类型对齐
        XCTAssertEqual(items[1].defaultValue, .int(20))
    }

    func testDynamicGroupAndPickerDecode() throws {
        var writer = PostcardWriter()
        writer.varint(1)
        writer.string("group")
        writer.string("")
        writer.string("分组")
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.optionalStringList(nil)
        writer.varint(0)
        writer.optionalString("脚注")
        writer.varint(1)
        // picker 子项，映射成 select 渲染
        writer.string("picker")
        writer.string("sort")
        writer.string("排序")
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.optionalStringList(nil)
        writer.varint(12)
        writer.stringList(["new", "hot"])
        writer.optionalStringList(["最新", "热门"])
        writer.optionalString("hot")
        var reader = PostcardReader(writer.data)
        let items = try AidokuSettingItem.dynamicListDecoded(from: &reader)
        XCTAssertEqual(items.first?.footer, "脚注")
        XCTAssertEqual(items.first?.items?.first?.type, "select")
        XCTAssertEqual(items.first?.items?.first?.defaultValue,
                       .string("hot"))
    }

    func testDynamicUnknownVariantThrows() {
        var writer = PostcardWriter()
        writer.varint(1)
        writer.string("switch")
        writer.string("k")
        writer.string("t")
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.optionalString(nil)
        writer.optionalStringList(nil)
        writer.varint(99)
        var reader = PostcardReader(writer.data)
        XCTAssertThrowsError(
            try AidokuSettingItem.dynamicListDecoded(from: &reader))
    }

    // MARK: 静态/动态合并

    func testMergedDynamicOverridesSameKey() {
        var staticItem = AidokuSettingItem(type: "switch")
        staticItem.key = "a"
        var other = AidokuSettingItem(type: "text")
        other.key = "b"
        var dynamicItem = AidokuSettingItem(type: "switch")
        dynamicItem.key = "a"
        dynamicItem.title = "动态版"
        let merged = AidokuSettingItem.merged(
            static: [staticItem, other], dynamic: [dynamicItem])
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged.first?.key, "b")
        XCTAssertEqual(merged.last?.title, "动态版")
    }

    private static func f64Data(_ value: Double) -> Data {
        var bits = value.bitPattern.littleEndian
        return withUnsafeBytes(of: &bits) { Data($0) }
    }
}
