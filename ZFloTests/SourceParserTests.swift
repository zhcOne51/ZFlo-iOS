import XCTest
@testable import ZFlo

/// 源解析单测：从桌面 SourceFetcher.test.ts 的解析用例翻译
final class SourceParserTests: XCTestCase {

    private func makeSource() -> SourceItem {
        SourceItem(
            id: "s1",
            name: "测试源",
            type: "vod",
            url: "https://example.com/api.php/provide/vod",
            group: "默认",
            protocolType: "json",
            createdAt: 0,
            updatedAt: 0
        )
    }

    func testDetectProtocol() {
        XCTAssertEqual(SourceParser.detectProtocol(url: "https://a.com/list.m3u8", explicit: nil), "m3u")
        XCTAssertEqual(SourceParser.detectProtocol(url: "https://a.com/list.txt", explicit: nil), "txt")
        XCTAssertEqual(SourceParser.detectProtocol(url: "https://a.com/api.php", explicit: nil), "json")
        XCTAssertEqual(SourceParser.detectProtocol(url: "https://a.com/x", explicit: "m3u"), "m3u")
    }

    func testIsCollectorUrl() {
        XCTAssertTrue(SourceParser.isCollectorUrl("https://a.com/api.php/provide/vod"))
        XCTAssertTrue(SourceParser.isCollectorUrl("https://a.com/inc/api/vod"))
        XCTAssertFalse(SourceParser.isCollectorUrl("https://a.com/list.m3u8"))
    }

    func testParseM3u() {
        let text = """
        #EXTM3U
        #EXTINF:-1 tvg-name="CCTV1" tvg-logo="https://a.com/logo.png" group-title="央视",CCTV1
        https://a.com/cctv1.m3u8
        #EXTINF:-1,湖南卫视
        https://a.com/hunan.m3u8
        """
        var source = makeSource()
        source.protocolType = "m3u"
        let entries = SourceParser.parseM3uList(text: text, source: source)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].name, "CCTV1")
        XCTAssertEqual(entries[0].sourceType, "live")
        XCTAssertEqual(entries[1].name, "湖南卫视")
    }

    func testParseTxtWithGenre() {
        let text = """
        央视频道,#genre#
        CCTV-1,https://a.com/cctv1.m3u8
        卫视,#genre#
        湖南卫视,https://a.com/hunan.m3u8
        """
        var source = makeSource()
        source.protocolType = "txt"
        let entries = SourceParser.parseTxtList(text: text, source: source)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].group, "央视频道")
        XCTAssertEqual(entries[1].group, "卫视")
    }

    func testParseVodJson() {
        let json = """
        {
          "code": 1,
          "list": [
            {
              "vod_id": 1,
              "vod_name": "测试电影",
              "type_name": "动作",
              "vod_pic": "https://a.com/pic.jpg",
              "vod_remarks": "1080P",
              "vod_play_url": "线路1$https://a.com/movie.m3u8#线路2$https://b.com/movie.m3u8"
            },
            {
              "vod_name": "第二部",
              "vod_play_url": "https://c.com/second.mp4"
            }
          ]
        }
        """
        let source = makeSource()
        let entries = SourceParser.parseVodJson(json, source: source)
        XCTAssertEqual(entries.count, 3) // 第一条 2 线路 + 第二条 1
        XCTAssertTrue(entries[0].name.contains("测试电影"))
        XCTAssertEqual(entries[0].isHls, true)
        XCTAssertEqual(entries[0].referer, nil) // 无 headers 时
        XCTAssertEqual(entries[1].name.contains("第二部"), true)
    }

    func testParsePlayUrlFieldPrefersM3u8() {
        // 单组（无 $$$）：组内两条集，含 m3u8 的组被选中返回
        let field = "share$https://a.com/share/xxx#播放$https://a.com/movie.m3u8"
        let plays = SourceParser.parsePlayUrlField(field)
        XCTAssertEqual(plays.count, 2)
        // 返回的组内存在 m3u8 直链（避开纯中转页组）
        XCTAssertTrue(plays.contains(where: { $0.url.contains("movie.m3u8") }))
    }

    func testParsePlayUrlFieldPrefersM3u8Group() {
        // 两组（$$$ 分隔）：第一组全是中转页，第二组含 m3u8 → 应选第二组
        let field = "中转$https://a.com/share/1$$$播放$https://a.com/movie.m3u8"
        let plays = SourceParser.parsePlayUrlField(field)
        XCTAssertEqual(plays.count, 1)
        XCTAssertTrue(plays[0].url.contains("movie.m3u8"))
        XCTAssertFalse(plays[0].url.contains("share"))
    }

    func testParseVodJsonObjectWrappers() {
        // data.list 包裹
        let json = """
        {"data": {"list": [{"vod_name": "A", "vod_play_url": "https://a.com/a.mp4"}]}}
        """
        let entries = SourceParser.parseVodJson(json, source: makeSource())
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].name, "A")
    }

    func testNormalizeUrl() {
        XCTAssertEqual(SourceParser.normalizeUrl(base: "https://a.com/list.m3u8", maybeRelative: "seg1.ts"),
                       "https://a.com/seg1.ts")
        XCTAssertEqual(SourceParser.normalizeUrl(base: "https://a.com/list.m3u8", maybeRelative: "//cdn.com/x.ts"),
                       "https://cdn.com/x.ts")
    }

    func testParseSubscriptionTvbox() {
        let json = """
        {
          "sites": [
            {"name": "采集A", "type": 1, "api": "https://a.com/api.php/provide/vod"},
            {"name": "Spider", "type": 3, "api": "csp_AppYs"},
            {"name": "不可搜", "type": 1, "api": "https://b.com/api.php/provide/vod", "searchable": 0}
          ],
          "lives": [
            {"name": "直播A", "type": 0, "url": "https://a.com/live.m3u"}
          ]
        }
        """
        let sub = SourceItem(id: "sub", name: "订阅", type: "subscription", url: "https://a.com/fun.json")
        let candidates = SourceParser.parseSubscriptionSources(text: json, source: sub)
        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(candidates[0].name, "采集A")
        XCTAssertEqual(candidates[0].type, "vod")
        XCTAssertEqual(candidates[1].type, "live")
    }

    func testParseSubscriptionJsonpAndBom() {
        let text = "\u{FEFF}callback({\"sites\":[{\"name\":\"A\",\"type\":1,\"api\":\"https://a.com/api.php/provide/vod\"}]});"
        let sub = SourceItem(id: "sub", name: "订阅", type: "subscription", url: "https://a.com/fun.json")
        let candidates = SourceParser.parseSubscriptionSources(text: text, source: sub)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates[0].url, "https://a.com/api.php/provide/vod")
    }

    func testParseVodWithoutTotalStillHasEntries() {
        let json = """
        {"code": 1, "list": [{"vod_name": "A", "vod_play_url": "https://a.com/a.m3u8"}]}
        """
        let entries = SourceParser.parseVodJson(json, source: makeSource())
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].isHls, true)
    }

    func testParseEscapedJsonUrl() {
        let json = """
        {"list": [{"vod_name": "B", "vod_play_url": "https:\\/\\/a.com\\/b.m3u8"}]}
        """
        let entries = SourceParser.parseVodJson(json, source: makeSource())
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].networkUrl, "https://a.com/b.m3u8")
    }
}
