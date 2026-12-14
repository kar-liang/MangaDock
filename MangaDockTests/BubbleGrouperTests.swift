import XCTest
@testable import MangaDock

/// 气泡合并：Vision 把竖排日文每列当一行，合并错了台词就散架。
final class BubbleGrouperTests: XCTestCase {

    private func line(_ text: String, x: CGFloat, y: CGFloat,
                      w: CGFloat, h: CGFloat, confidence: Float = 0.9) -> BubbleGrouper.Line {
        BubbleGrouper.Line(text: text,
                           rect: NormalizedRect(x: x, y: y, width: w, height: h),
                           confidence: confidence)
    }

    func testEmptyAndSingle() {
        XCTAssertTrue(BubbleGrouper.group([]).isEmpty)
        let groups = BubbleGrouper.group([line("你好", x: 0.1, y: 0.1, w: 0.2, h: 0.03)])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.text, "你好")
    }

    func testLowConfidenceFiltered() {
        let groups = BubbleGrouper.group([
            line("噪声", x: 0.1, y: 0.1, w: 0.2, h: 0.03, confidence: 0.05),
        ])
        XCTAssertTrue(groups.isEmpty)
    }

    func testHorizontalLinesMergeIntoOneBubble() {
        // 同一气泡的两行横排文字：位置相邻，应并成一段并按上下顺序拼
        let groups = BubbleGrouper.group([
            line("HELLO", x: 0.30, y: 0.20, w: 0.30, h: 0.03),
            line("WORLD", x: 0.30, y: 0.245, w: 0.30, h: 0.03),
        ])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.text, "HELLO WORLD")
        XCTAssertEqual(groups.first?.lineCount, 2)
    }

    func testFarApartBubblesStaySeparate() {
        let groups = BubbleGrouper.group([
            line("上", x: 0.40, y: 0.10, w: 0.20, h: 0.03),
            line("下", x: 0.40, y: 0.80, w: 0.20, h: 0.03),
        ])
        XCTAssertEqual(groups.count, 2)
        // 阅读顺序：上在前
        XCTAssertEqual(groups.first?.text, "上")
        XCTAssertEqual(groups.last?.text, "下")
    }

    func testVerticalColumnsMergeRightToLeft() {
        // 竖排日文两列：右列先读，拼出来不加空格
        let groups = BubbleGrouper.group([
            line("こん", x: 0.55, y: 0.20, w: 0.04, h: 0.20),
            line("にちは", x: 0.48, y: 0.20, w: 0.04, h: 0.25),
        ])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.vertical, true)
        XCTAssertEqual(groups.first?.text, "こんにちは")
    }

    func testJoinAddsSpaceForLatinOnly() {
        let lines = [
            line("HELLO", x: 0.1, y: 0.1, w: 0.2, h: 0.03),
            line("WORLD", x: 0.1, y: 0.14, w: 0.2, h: 0.03),
        ]
        XCTAssertEqual(BubbleGrouper.join(lines, vertical: false), "HELLO WORLD")

        let cjk = [
            line("你好", x: 0.1, y: 0.1, w: 0.2, h: 0.03),
            line("世界", x: 0.1, y: 0.14, w: 0.2, h: 0.03),
        ]
        XCTAssertEqual(BubbleGrouper.join(cjk, vertical: false), "你好世界")
    }
}
