import Foundation

/// 拼音工具：对齐 src/shared/utils/pinyin.ts
/// 常用字映射表 + 全拼 / 首字母 / 模糊匹配 / 打分
enum Pinyin {
    /// 常用汉字 → 拼音（来自桌面 pinyin.ts 的映射表）
    static let map: [Character: String] = [
        "阿": "a", "啊": "a",
        "吧": "ba", "八": "ba", "巴": "ba", "爸": "ba", "罢": "ba",
        "擦": "ca", "才": "cai", "草": "cao", "册": "ce", "曾": "ceng",
        "查": "cha", "差": "cha", "长": "chang", "场": "chang", "车": "che",
        "成": "cheng", "吃": "chi", "出": "chu", "处": "chu", "传": "chuan",
        "创": "chuang", "春": "chun", "词": "ci", "次": "ci", "从": "cong",
        "村": "cun", "错": "cuo", "大": "da", "打": "da", "代": "dai",
        "但": "dan", "当": "dang", "刀": "dao", "到": "dao", "道": "dao",
        "的": "de", "得": "de", "地": "di", "点": "dian", "电": "dian",
        "调": "diao", "定": "ding", "东": "dong", "动": "dong", "都": "dou",
        "读": "du", "度": "du", "短": "duan", "对": "dui", "多": "duo",
        "儿": "er", "二": "er", "发": "fa", "法": "fa", "翻": "fan",
        "方": "fang", "房": "fang", "放": "fang", "非": "fei", "飞": "fei",
        "分": "fen", "风": "feng", "否": "fou", "夫": "fu", "服": "fu",
        "父": "fu", "复": "fu", "该": "gai", "改": "gai", "干": "gan",
        "感": "gan", "刚": "gang", "高": "gao", "告": "gao", "哥": "ge",
        "歌": "ge", "个": "ge", "给": "gei", "根": "gen", "更": "geng",
        "工": "gong", "公": "gong", "共": "gong", "够": "gou", "古": "gu",
        "故": "gu", "关": "guan", "观": "guan", "管": "guan", "光": "guang",
        "广": "guang", "国": "guo", "过": "guo", "海": "hai", "孩": "hai",
        "好": "hao", "号": "hao", "和": "he", "河": "he", "黑": "hei",
        "很": "hen", "红": "hong", "后": "hou", "候": "hou", "互": "hu",
        "户": "hu", "花": "hua", "化": "hua", "话": "hua", "坏": "huai",
        "还": "huan", "换": "huan", "黄": "huang", "回": "hui", "会": "hui",
        "婚": "hun", "活": "huo", "火": "huo", "机": "ji", "基": "ji",
        "级": "ji", "极": "ji", "几": "ji", "己": "ji", "记": "ji",
        "技": "ji", "计": "ji", "际": "ji", "加": "jia", "家": "jia",
        "假": "jia", "间": "jian", "见": "jian", "建": "jian", "江": "jiang",
        "讲": "jiang", "交": "jiao", "教": "jiao", "叫": "jiao", "接": "jie",
        "节": "jie", "结": "jie", "解": "jie", "姐": "jie", "界": "jie",
        "金": "jin", "近": "jin", "进": "jin", "经": "jing", "精": "jing",
        "井": "jing", "净": "jing", "静": "jing", "九": "jiu", "久": "jiu",
        "旧": "jiu", "就": "jiu", "局": "ju", "举": "ju", "巨": "ju",
        "觉": "jue", "决": "jue", "开": "kai", "看": "kan", "康": "kang",
        "考": "kao", "科": "ke", "可": "ke", "客": "ke", "课": "ke",
        "空": "kong", "口": "kou", "苦": "ku", "快": "kuai", "宽": "kuan",
        "况": "kuang", "矿": "kuang", "困": "kun", "拉": "la", "来": "lai",
        "老": "lao", "乐": "le", "了": "le", "类": "lei", "冷": "leng",
        "离": "li", "理": "li", "力": "li", "历": "li", "立": "li",
        "利": "li", "连": "lian", "联": "lian", "脸": "lian", "练": "lian",
        "良": "liang", "两": "liang", "亮": "liang", "量": "liang", "林": "lin",
        "临": "lin", "灵": "ling", "刘": "liu", "六": "liu", "龙": "long",
        "路": "lu", "旅": "lv", "妈": "ma", "马": "ma", "吗": "ma",
        "买": "mai", "卖": "mai", "满": "man", "忙": "mang", "毛": "mao",
        "么": "me", "没": "mei", "美": "mei", "每": "mei", "妹": "mei",
        "门": "men", "们": "men", "米": "mi", "面": "mian", "民": "min",
        "名": "ming", "明": "ming", "命": "ming", "母": "mu", "目": "mu",
        "那": "na", "南": "nan", "难": "nan", "内": "nei", "能": "neng",
        "你": "ni", "年": "nian", "娘": "niang", "鸟": "niao", "牛": "niu",
        "农": "nong", "女": "nv", "欧": "ou", "怕": "pa", "排": "pai",
        "判": "pan", "旁": "pang", "跑": "pao", "朋": "peng", "批": "pi",
        "平": "ping", "破": "po", "期": "qi", "七": "qi", "其": "qi",
        "奇": "qi", "起": "qi", "气": "qi", "器": "qi", "千": "qian",
        "前": "qian", "钱": "qian", "强": "qiang", "亲": "qin", "青": "qing",
        "清": "qing", "情": "qing", "请": "qing", "区": "qu", "去": "qu",
        "全": "quan", "确": "que", "然": "ran", "让": "rang", "热": "re",
        "人": "ren", "认": "ren", "日": "ri", "容": "rong", "色": "se",
        "山": "shan", "善": "shan", "上": "shang", "少": "shao", "社": "she",
        "设": "she", "身": "shen", "深": "shen", "神": "shen", "生": "sheng",
        "声": "sheng", "师": "shi", "十": "shi", "时": "shi", "实": "shi",
        "史": "shi", "使": "shi", "始": "shi", "世": "shi", "市": "shi",
        "事": "shi", "式": "shi", "室": "shi", "是": "shi", "书": "shu",
        "水": "shui", "说": "shuo", "思": "si", "死": "si", "四": "si",
        "送": "song", "苏": "su", "算": "suan", "虽": "sui", "岁": "sui",
        "孙": "sun", "他": "ta", "她": "ta", "台": "tai", "太": "tai",
        "谈": "tan", "唐": "tang", "特": "te", "提": "ti", "题": "ti",
        "天": "tian", "条": "tiao", "铁": "tie", "听": "ting", "停": "ting",
        "通": "tong", "同": "tong", "头": "tou", "图": "tu", "土": "tu",
        "团": "tuan", "推": "tui", "外": "wai", "完": "wan", "万": "wan",
        "王": "wang", "网": "wang", "往": "wang", "忘": "wang", "望": "wang",
        "为": "wei", "位": "wei", "委": "wei", "文": "wen", "问": "wen",
        "我": "wo", "五": "wu", "午": "wu", "务": "wu", "物": "wu",
        "西": "xi", "希": "xi", "息": "xi", "习": "xi", "喜": "xi",
        "系": "xi", "细": "xi", "下": "xia", "先": "xian", "现": "xian",
        "线": "xian", "县": "xian", "相": "xiang", "香": "xiang", "想": "xiang",
        "向": "xiang", "象": "xiang", "像": "xiang", "小": "xiao", "笑": "xiao",
        "些": "xie", "写": "xie", "谢": "xie", "心": "xin", "新": "xin",
        "信": "xin", "星": "xing", "行": "xing", "形": "xing", "性": "xing",
        "姓": "xing", "兄": "xiong", "休": "xiu", "修": "xiu", "秀": "xiu",
        "许": "xu", "学": "xue", "雪": "xue", "言": "yan", "研": "yan",
        "眼": "yan", "演": "yan", "阳": "yang", "洋": "yang", "样": "yang",
        "要": "yao", "药": "yao", "也": "ye", "业": "ye", "叶": "ye",
        "页": "ye", "夜": "ye", "一": "yi", "衣": "yi", "医": "yi",
        "已": "yi", "以": "yi", "意": "yi", "义": "yi", "艺": "yi",
        "易": "yi", "亿": "yi", "因": "yin", "引": "yin", "印": "yin",
        "英": "ying", "应": "ying", "影": "ying", "映": "ying", "硬": "ying",
        "用": "yong", "永": "yong", "由": "you", "油": "you", "游": "you",
        "友": "you", "有": "you", "又": "you", "右": "you", "于": "yu",
        "余": "yu", "鱼": "yu", "雨": "yu", "语": "yu", "元": "yuan",
        "原": "yuan", "源": "yuan", "远": "yuan", "院": "yuan", "月": "yue",
        "越": "yue", "云": "yun", "运": "yun", "再": "zai",
        "在": "zai", "咱": "zan", "早": "zao", "怎": "zen", "展": "zhan",
        "站": "zhan", "张": "zhang", "章": "zhang", "找": "zhao",
        "照": "zhao", "着": "zhao", "真": "zhen", "正": "zheng", "整": "zheng",
        "之": "zhi", "支": "zhi", "知": "zhi", "直": "zhi", "指": "zhi",
        "至": "zhi", "制": "zhi", "质": "zhi", "中": "zhong", "种": "zhong",
        "重": "zhong", "周": "zhou", "主": "zhu", "住": "zhu", "注": "zhu",
        "专": "zhuan", "转": "zhuan", "装": "zhuang", "状": "zhuang",
        "追": "zhui", "准": "zhun", "资": "zi", "子": "zi", "字": "zi",
        "自": "zi", "总": "zong", "走": "zou", "族": "zu", "组": "zu",
        "最": "zui", "罪": "zui", "左": "zuo", "作": "zuo", "做": "zuo",
        "坐": "zuo", "座": "zuo"
    ]

    static func getCharPinyin(_ char: Character) -> String {
        map[char] ?? String(char).lowercased()
    }

    /// 全拼："我们" → "women"
    static func toPinyin(_ text: String) -> String {
        text.reduce(into: "") { $0.append(getCharPinyin($1)) }
    }

    /// 首字母："我们" → "wm"
    static func toPinyinInitials(_ text: String) -> String {
        var result = ""
        for char in text {
            if let pinyin = map[char] {
                result.append(pinyin.first ?? Character(""))
            } else if char.isLetter {
                result.append(char.lowercased())
            }
        }
        return result
    }

    static func fuzzyMatch(text: String, query: String) -> Bool {
        let lowerText = text.lowercased()
        let lowerQuery = query.lowercased()
        if lowerText.contains(lowerQuery) { return true }
        if toPinyin(text).contains(lowerQuery) { return true }
        if toPinyinInitials(text).contains(lowerQuery) { return true }
        if isFuzzyMatch(lowerText, lowerQuery) { return true }
        return false
    }

    static func isFuzzyMatch(_ text: String, _ query: String) -> Bool {
        var ti = text.startIndex
        var qi = query.startIndex
        while ti < text.endIndex && qi < query.endIndex {
            if text[ti] == query[qi] {
                qi = query.index(after: qi)
            }
            ti = text.index(after: ti)
        }
        return qi == query.endIndex
    }

    static func calculateFuzzyScore(text: String, query: String) -> Int {
        let lowerText = text.lowercased()
        let lowerQuery = query.lowercased()
        if lowerText == lowerQuery { return 1000 }
        if lowerText.hasPrefix(lowerQuery) {
            return 500 + Int((Double(lowerQuery.count) / Double(lowerText.count)) * 100)
        }
        if lowerText.contains(lowerQuery) {
            return 300 + Int((Double(lowerQuery.count) / Double(lowerText.count)) * 50)
        }
        let textPinyin = toPinyin(text)
        if textPinyin == lowerQuery { return 400 }
        if textPinyin.hasPrefix(lowerQuery) { return 250 }
        if textPinyin.contains(lowerQuery) { return 150 }
        let textInitials = toPinyinInitials(text)
        if textInitials == lowerQuery { return 350 }
        if textInitials.hasPrefix(lowerQuery) { return 200 }
        if textInitials.contains(lowerQuery) { return 100 }
        if isFuzzyMatch(lowerText, lowerQuery) { return 50 }
        return 0
    }
}
