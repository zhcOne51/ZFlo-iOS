import Foundation

/// 自然排序：对齐 src/shared/utils/naturalCompare.ts
/// 按「中文数字 / 阿拉伯数字 / 其他字符」三类分段比较，保证与桌面端排序一致。
enum NaturalCompare {
    static let chineseNumberMap: [Character: Int] = [
        "零": 0, "一": 1, "二": 2, "三": 3, "四": 4,
        "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
        "十": 10, "百": 100, "千": 1000, "万": 10000,
        "〇": 0, "壹": 1, "贰": 2, "叁": 3, "肆": 4,
        "伍": 5, "陆": 6, "柒": 7, "捌": 8, "玖": 9,
        "拾": 10
    ]
    static let chineseNumChars: Set<Character> = Set("零一二三四五六七八九十百千万〇壹贰叁肆伍陆柒捌玖拾")

    private static var tokenCache: [String: [AnyHashable]] = [:]
    static let cacheLimit = 20000
    private static let tokenCacheLock = NSLock()

    /// 解析纯中文数字串（"三百二十一" → 321）
    static func parseChineseNumber(_ str: String) -> Int? {
        guard !str.isEmpty else { return nil }
        let chars = Array(str)
        guard chars.allSatisfy({ chineseNumberMap[$0] != nil }) else { return nil }
        var result = 0
        var temp = 0
        for ch in chars {
            let val = chineseNumberMap[ch]!
            if val >= 10 {
                if temp == 0 { temp = 1 }
                temp *= val
                result += temp
                temp = 0
            } else {
                temp = val
            }
        }
        result += temp
        return result
    }

    /// 三类分段：中文数字段 / 数字段 / 其他段（对齐 TS 的正则 TOKEN_PATTERN）
    static func tokenize(_ input: String) -> [AnyHashable] {
        tokenCacheLock.lock()
        if let cached = tokenCache[input] {
            tokenCacheLock.unlock()
            return cached
        }
        tokenCacheLock.unlock()
        var tokens: [AnyHashable] = []
        var acc = ""
        var accIsChinese: Bool?
        var accIsDigit: Bool?

        func flush() {
            guard !acc.isEmpty else { return }
            if accIsChinese == true, let n = parseChineseNumber(acc) {
                tokens.append(n)
            } else if accIsDigit == true, let n = Int(acc) {
                tokens.append(n)
            } else {
                tokens.append(acc)
            }
            acc = ""
            accIsChinese = nil
            accIsDigit = nil
        }

        for ch in input {
            let isCN = chineseNumChars.contains(ch)
            let isDigit = ch.isNumber
            if isCN && !(accIsChinese == true) {
                flush()
            }
            if isDigit && !(accIsDigit == true) {
                flush()
            }
            if !isCN && !isDigit {
                flush()
            }
            if isCN {
                accIsChinese = true
                accIsDigit = false
            } else if isDigit {
                accIsDigit = true
                accIsChinese = false
            } else {
                accIsChinese = false
                accIsDigit = false
            }
            acc.append(ch)
        }
        flush()

        tokenCacheLock.lock()
        if tokenCache.count >= cacheLimit { tokenCache.removeAll() }
        tokenCache[input] = tokens
        tokenCacheLock.unlock()
        return tokens
    }

    static func compare(_ a: String, _ b: String) -> Int {
        let ax = tokenize(a)
        let bx = tokenize(b)
        let n = min(ax.count, bx.count)
        for i in 0..<n {
            let an = ax[i]
            let bn = bx[i]
            if let ai = an as? Int, let bi = bn as? Int {
                if ai < bi { return -1 }
                if ai > bi { return 1 }
            } else if an is Int {
                return -1
            } else if bn is Int {
                return 1
            } else {
                let sa = an as! String
                let sb = bn as! String
                if sa < sb { return -1 }
                if sa > sb { return 1 }
            }
        }
        return ax.count - bx.count
    }
}
