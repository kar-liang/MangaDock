import XCTest
@testable import MangaDock

/// 长图分片（3.4 修「只翻上半页」的那套）。分片数算错 = 下半页又丢了。
final class ComicOCRTilingTests: XCTestCase {

    func testNormalPageNotTiled() {
        XCTAssertEqual(ComicOCR.tileCount(pixelWidth: 1600, pixelHeight: 2400), 1)
        XCTAssertEqual(ComicOCR.tileCount(pixelWidth: 1000, pixelHeight: 1000), 1)
        XCTAssertEqual(ComicOCR.tileCount(pixelWidth: 1200, pixelHeight: 1800), 1)
    }

    func testTallPageTiled() {
        // 800×12000：片高 2000、步进 1680 → 1 + ceil(10000/1680) = 7
        XCTAssertEqual(ComicOCR.tileCount(pixelWidth: 800, pixelHeight: 12000), 7)
        XCTAssertEqual(ComicOCR.tileCount(pixelWidth: 800, pixelHeight: 8000), 5)
        XCTAssertEqual(ComicOCR.tileCount(pixelWidth: 1200, pixelHeight: 2600), 2)
    }

    func testBoundary() {
        // 高正好 2000 不切；2001 且是长条图切成 2
        XCTAssertEqual(ComicOCR.tileCount(pixelWidth: 800, pixelHeight: 2000), 1)
        XCTAssertEqual(ComicOCR.tileCount(pixelWidth: 800, pixelHeight: 2001), 2)
        // 高但不长条（接近方形的大图）不切
        XCTAssertEqual(ComicOCR.tileCount(pixelWidth: 4000, pixelHeight: 5000), 1)
    }

    func testDeduplicateOverlap() {
        // 重叠区同一行被两片各认一次：同文同位只留置信度高的
        let a = BubbleGrouper.Line(
            text: "HELLO",
            rect: NormalizedRect(x: 0.30, y: 0.160, width: 0.30, height: 0.010),
            confidence: 0.7)
        let b = BubbleGrouper.Line(
            text: "HELLO",
            rect: NormalizedRect(x: 0.30, y: 0.161, width: 0.30, height: 0.010),
            confidence: 0.95)
        let result = ComicOCR.deduplicate([a, b])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.confidence, 0.95)
    }

    func testDeduplicateKeepsSameTextAtDifferentPlaces() {
        // 两处一样的拟声词不是重复，不能误删
        let a = BubbleGrouper.Line(
            text: "ドキドキ",
            rect: NormalizedRect(x: 0.30, y: 0.10, width: 0.30, height: 0.010),
            confidence: 0.9)
        let b = BubbleGrouper.Line(
            text: "ドキドキ",
            rect: NormalizedRect(x: 0.30, y: 0.70, width: 0.30, height: 0.010),
            confidence: 0.9)
        XCTAssertEqual(ComicOCR.deduplicate([a, b]).count, 2)
    }

    func testDeduplicateKeepsDifferentTextAtSamePlace() {
        let a = BubbleGrouper.Line(
            text: "HELLO",
            rect: NormalizedRect(x: 0.30, y: 0.16, width: 0.30, height: 0.010),
            confidence: 0.9)
        let b = BubbleGrouper.Line(
            text: "WORLD",
            rect: NormalizedRect(x: 0.30, y: 0.16, width: 0.30, height: 0.010),
            confidence: 0.9)
        XCTAssertEqual(ComicOCR.deduplicate([a, b]).count, 2)
    }
}
