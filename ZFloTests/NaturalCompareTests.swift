import XCTest
@testable import ZFlo

/// 自然排序单测：从桌面 naturalCompare.test.ts 翻译，保证等价
final class NaturalCompareTests: XCTestCase {

    func testDigitsCompareNumerically() {
        XCTAssertLessThan(NaturalCompare.compare("第2集", "第10集"), 0)
        XCTAssertGreaterThan(NaturalCompare.compare("第10集", "第2集"), 0)
    }

    func testChineseNumbersCompareNumerically() {
        XCTAssertLessThan(NaturalCompare.compare("第三集", "第十二集"), 0)
    }

    func testDigitsBeforeText() {
        XCTAssertLessThan(NaturalCompare.compare("2", "a"), 0)
    }

    func testEqualAndPrefix() {
        XCTAssertEqual(NaturalCompare.compare("abc", "abc"), 0)
        XCTAssertLessThan(NaturalCompare.compare("abc", "abcd"), 0)
    }

    func testChineseAndArabicDigitsEqual() {
        XCTAssertEqual(NaturalCompare.compare("第十集", "第10集"), 0)
    }

    func testStableRepeatedSort() {
        let list = ["第10集", "第2集", "第1集", "第3集"]
        let sorted1 = list.sorted { NaturalCompare.compare($0, $1) < 0 }
        XCTAssertEqual(sorted1, ["第1集", "第2集", "第3集", "第10集"])
        let sorted2 = list.sorted { NaturalCompare.compare($0, $1) < 0 }
        XCTAssertEqual(sorted2, ["第1集", "第2集", "第3集", "第10集"])
    }
}
