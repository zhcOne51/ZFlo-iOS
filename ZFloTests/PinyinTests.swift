import XCTest
@testable import ZFlo

/// 拼音工具单测：从桌面 pinyin.test.ts 语义翻译
final class PinyinTests: XCTestCase {

    func testToPinyin() {
        XCTAssertEqual(Pinyin.toPinyin("我们"), "women")
        XCTAssertEqual(Pinyin.toPinyin("中国"), "zhongguo")
    }

    func testToPinyinInitials() {
        XCTAssertEqual(Pinyin.toPinyinInitials("我们"), "wm")
        XCTAssertEqual(Pinyin.toPinyinInitials("中国"), "zg")
    }

    func testFuzzyMatchSubstring() {
        XCTAssertTrue(Pinyin.fuzzyMatch(text: "我们爱学习", query: "学习"))
        XCTAssertFalse(Pinyin.fuzzyMatch(text: "abc", query: "xyz"))
    }

    func testFuzzyMatchPinyin() {
        XCTAssertTrue(Pinyin.fuzzyMatch(text: "武林外传", query: "wulin"))
        XCTAssertTrue(Pinyin.fuzzyMatch(text: "武林外传", query: "w"))
    }

    func testFuzzyMatchSubsequence() {
        XCTAssertTrue(Pinyin.fuzzyMatch(text: "abandon", query: "adn"))
    }

    func testFuzzyScore() {
        XCTAssertEqual(Pinyin.calculateFuzzyScore(text: "abc", query: "abc"), 1000)
        XCTAssertGreaterThan(Pinyin.calculateFuzzyScore(text: "abcd", query: "abc"),
                             Pinyin.calculateFuzzyScore(text: "xyzabc", query: "abc"))
        XCTAssertEqual(Pinyin.calculateFuzzyScore(text: "abc", query: "xyz"), 0)
    }
}
