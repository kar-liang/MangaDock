import XCTest
@testable import MangaDock

/// 自然序排序：漫画页序/话序全靠它，排错了就是跳话看。
final class NaturalSortTests: XCTestCase {

    func testChapterOrder() {
        let names = ["第10话", "第2话", "第1话", "第20话", "第3话"]
        XCTAssertEqual(names.sorted(by: NaturalSort.less),
                       ["第1话", "第2话", "第3话", "第10话", "第20话"])
    }

    func testLeadingZeros() {
        XCTAssertTrue(NaturalSort.less("第02话", "第10话"))
        XCTAssertTrue(NaturalSort.less("001.jpg", "002.jpg"))
        XCTAssertTrue(NaturalSort.less("002.jpg", "010.jpg"))
    }

    func testNumberBeforeText() {
        XCTAssertTrue(NaturalSort.less("2", "a"))
        XCTAssertFalse(NaturalSort.less("a", "2"))
    }

    func testCaseInsensitive() {
        XCTAssertTrue(NaturalSort.less("Page2", "page10"))
    }

    func testMixedSegments() {
        let names = ["vol2-10", "vol2-2", "vol10-1", "vol2-1"]
        XCTAssertEqual(names.sorted(by: NaturalSort.less),
                       ["vol2-1", "vol2-2", "vol2-10", "vol10-1"])
    }

    func testAbsurdlyLongDigitRunDoesNotOverflow() {
        // 超长数字串不该让 Int 溢出崩掉
        XCTAssertFalse(NaturalSort.less("99999999999999999999", "1"))
        XCTAssertTrue(NaturalSort.less("1", "99999999999999999999"))
    }

    func testTokens() {
        XCTAssertEqual(NaturalSort.tokens("第02话"),
                       [.text("第"), .number(2), .text("话")])
        XCTAssertEqual(NaturalSort.tokens("abc"),
                       [.text("abc")])
        XCTAssertEqual(NaturalSort.tokens("007"),
                       [.number(7)])
    }
}
