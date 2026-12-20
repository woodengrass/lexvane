#if DEBUG
extension Catalog {
    static let preview = Catalog(
        senses: (StudyWord.previewWords + StudyWord.additionalPreviewWords).map { DictionarySense($0) } + charge,
        version: "demo-4"
    )

    private static let charge: [DictionarySense] = [
        DictionarySense(
            StudyWord(id: "demo-63", word: "charge", aliases: ["charges", "charged", "charging"],
                      partOfSpeech: "動詞", meaning: "收費；索價",
                      example: "The hotel charges extra for breakfast.",
                      translation: "這間飯店的早餐要另外收費。", firstUsage: .example),
            additionalExamples: [
                .init(english: "How much did they charge you for the repair?", translation: "他們收了你多少維修費？")
            ],
            collocations: [
                .init(english: "charge a fee", translation: "收取費用"),
                .init(english: "charge extra", translation: "額外收費")
            ]
        ),
        DictionarySense(
            StudyWord(id: "demo-64", word: "charge", aliases: ["charges", "charged", "charging"],
                      partOfSpeech: "動詞", meaning: "充電",
                      example: "I forgot to charge my phone last night.",
                      translation: "我昨晚忘了幫手機充電。", firstUsage: .phrase("charge a battery", translation: "替電池充電"))
        ),
        DictionarySense(
            StudyWord(id: "demo-65", word: "charge", aliases: ["charges"],
                      partOfSpeech: "名詞", meaning: "費用",
                      example: "There is no extra charge for parking.",
                      translation: "停車不用另外付費。", firstUsage: .example),
            collocations: [.init(english: "service charge", translation: "服務費")]
        )
    ]
}

extension StudyWord {
    static let previewWords: [StudyWord] = [
        .init(
            id: "demo-01",
            word: "abandon",
            aliases: ["abandons", "abandoned", "abandoning"],
            partOfSpeech: "動詞",
            meaning: "放棄；棄置",
            example: "The climbers had to abandon their attempt to reach the summit.",
            translation: "登山隊員不得不放棄登頂的嘗試。",
            firstUsage: .example
        ),
        .init(
            id: "demo-02",
            word: "borrow",
            aliases: ["borrows", "borrowed", "borrowing"],
            partOfSpeech: "動詞",
            meaning: "借入；借用",
            example: "I borrowed a novel from the school library.",
            translation: "我向學校圖書館借了一本小說。",
            firstUsage: .example
        ),
        .init(
            id: "demo-03",
            word: "clarify",
            aliases: ["clarifies", "clarified", "clarifying"],
            partOfSpeech: "動詞",
            meaning: "澄清；說明清楚",
            example: "A simple diagram helped clarify how the engine works.",
            translation: "一張簡單的示意圖讓人更清楚引擎的運作原理。"
        ),
        .init(
            id: "demo-04",
            word: "compare",
            aliases: ["compares", "compared", "comparing"],
            partOfSpeech: "動詞",
            meaning: "比較；對照",
            example: "We compared train fares before buying our tickets.",
            translation: "我們買票前先比較了火車票價。"
        ),
        .init(
            id: "demo-05",
            word: "donate",
            aliases: ["donates", "donated", "donating"],
            partOfSpeech: "動詞",
            meaning: "捐贈；捐款",
            example: "My sister donates blood twice a year.",
            translation: "我姊姊每年捐血兩次。"
        ),
        .init(
            id: "demo-06",
            word: "expand",
            aliases: ["expands", "expanded", "expanding"],
            partOfSpeech: "動詞",
            meaning: "擴大；膨脹",
            example: "Most metals expand when heated.",
            translation: "大多數金屬受熱時會膨脹。"
        ),
        .init(
            id: "demo-07",
            word: "hesitate",
            aliases: ["hesitates", "hesitated", "hesitating"],
            partOfSpeech: "動詞",
            meaning: "猶豫；遲疑",
            example: "I hesitated before opening the envelope.",
            translation: "我猶豫了一下才拆開信封。",
            firstUsage: .phrase("hesitate to ask", translation: "猶豫要不要開口問")
        ),
        .init(
            id: "demo-08",
            word: "look after",
            aliases: ["looks after", "looked after", "looking after"],
            partOfSpeech: "片語動詞",
            meaning: "照顧；照料",
            example: "My uncle looked after me when I had the flu.",
            translation: "我得流感時，舅舅照顧我。",
            firstUsage: .example
        ),
        .init(
            id: "demo-09",
            word: "postpone",
            aliases: ["postpones", "postponed", "postponing"],
            partOfSpeech: "動詞",
            meaning: "延後；延期",
            example: "The school postponed the sports day until next month.",
            translation: "學校把運動會延到下個月。",
            firstUsage: .phrase("postpone making a decision", translation: "延後做決定")
        ),
        .init(
            id: "demo-10",
            word: "reduce",
            aliases: ["reduces", "reduced", "reducing"],
            partOfSpeech: "動詞",
            meaning: "減少；降低",
            example: "Taking the bus to school reduced my travel costs.",
            translation: "搭公車上學降低了我的交通費。"
        ),
        .init(
            id: "demo-11",
            word: "remind",
            aliases: ["reminds", "reminded", "reminding"],
            partOfSpeech: "動詞",
            meaning: "提醒；使想起",
            example: "The smell of warm bread reminds me of my grandmother.",
            translation: "熱麵包的香氣讓我想起奶奶。",
            firstUsage: .phrase("remind me to call", translation: "提醒我打電話")
        ),
        .init(
            id: "demo-12",
            word: "repair",
            aliases: ["repairs", "repaired", "repairing"],
            partOfSpeech: "動詞",
            meaning: "修理；修補",
            example: "The city repaired the bridge after the typhoon.",
            translation: "颱風過後，市政府修好了那座橋。"
        ),
    ]

    // demo-13...62：OpenCode AI（GPT-6.3 Astra Fast）原創，prompt: preview-v1；未經人工審核或核准，不含官方資料，僅供私人 Debug 試用。
    static let additionalPreviewWords: [StudyWord] = [
        .init(
            id: "demo-13", word: "habitat", aliases: ["habitats"],
            partOfSpeech: "名詞", meaning: "棲地",
            example: "The wetland provides a habitat for several rare bird species.",
            translation: "這片濕地為好幾種稀有鳥類提供棲地。",
            firstUsage: .example
        ),
        .init(
            id: "demo-14", word: "evidence", aliases: [],
            partOfSpeech: "名詞", meaning: "證據",
            example: "We found evidence that mice had entered the lab.",
            translation: "我們找到老鼠曾經進入實驗室的證據。",
            firstUsage: .phrase("a piece of evidence", translation: "一項證據")
        ),
        .init(
            id: "demo-15", word: "criterion", aliases: ["criteria"],
            partOfSpeech: "名詞", meaning: "評判標準",
            example: "What criteria did the judges use to select the winning design?",
            translation: "評審根據哪些標準選出得獎的設計？",
            firstUsage: .phrase("meet the criteria", translation: "符合評判標準")
        ),
        .init(
            id: "demo-16", word: "scholarship", aliases: ["scholarships"],
            partOfSpeech: "名詞", meaning: "獎學金",
            example: "Her scholarship covers half of her tuition.",
            translation: "她的獎學金足以支付一半的學費。"
        ),
        .init(
            id: "demo-17", word: "deadline", aliases: ["deadlines"],
            partOfSpeech: "名詞", meaning: "截止期限",
            example: "I submitted my application an hour before the deadline.",
            translation: "我在截止前一小時送出申請。",
            firstUsage: .phrase("miss the deadline", translation: "錯過截止期限")
        ),
        .init(
            id: "demo-18", word: "hypothesis", aliases: ["hypotheses"],
            partOfSpeech: "名詞", meaning: "待驗證的假說",
            example: "We designed an experiment to test our hypothesis.",
            translation: "我們設計了一個實驗來驗證假說。"
        ),
        .init(
            id: "demo-19", word: "drought", aliases: ["droughts"],
            partOfSpeech: "名詞", meaning: "乾旱",
            example: "The drought forced farmers to plant less rice this year.",
            translation: "乾旱迫使農民今年減少水稻種植面積。"
        ),
        .init(
            id: "demo-20", word: "reservoir", aliases: ["reservoirs"],
            partOfSpeech: "名詞", meaning: "水庫",
            example: "Two towns get their drinking water from this reservoir.",
            translation: "有兩個城鎮的飲用水來自這座水庫。"
        ),
        .init(
            id: "demo-21", word: "gravity", aliases: [],
            partOfSpeech: "名詞", meaning: "重力",
            example: "Gravity pulls the ball back toward the ground.",
            translation: "重力把球拉回地面。"
        ),
        .init(
            id: "demo-22", word: "nutrient", aliases: ["nutrients"],
            partOfSpeech: "名詞", meaning: "養分",
            example: "Plant roots take in nutrients from the soil.",
            translation: "植物的根從土壤中吸收養分。"
        ),
        .init(
            id: "demo-23", word: "obstacle", aliases: ["obstacles"],
            partOfSpeech: "名詞", meaning: "阻礙",
            example: "High rent is a major obstacle for young shop owners.",
            translation: "高昂的租金是年輕店主面臨的一大阻礙。"
        ),
        .init(
            id: "demo-24", word: "privacy", aliases: [],
            partOfSpeech: "名詞", meaning: "隱私",
            example: "The nurse drew the curtain to protect my privacy.",
            translation: "護理師拉上簾子，保護我的隱私。"
        ),
        .init(
            id: "demo-25", word: "budget", aliases: ["budgets"],
            partOfSpeech: "名詞", meaning: "預算",
            example: "The new drums cost more than our entire club budget.",
            translation: "那套新鼓的價格超過了我們社團的全部預算。"
        ),
        .init(
            id: "demo-26", word: "pedestrian", aliases: ["pedestrians"],
            partOfSpeech: "名詞", meaning: "行人",
            example: "The driver stopped to let two pedestrians cross the street.",
            translation: "駕駛停車讓兩名行人過馬路。"
        ),
        .init(
            id: "demo-27", word: "shortage", aliases: ["shortages"],
            partOfSpeech: "名詞", meaning: "短缺",
            example: "A shortage of drivers led to longer waits for buses.",
            translation: "公車司機短缺，乘客等車的時間也變長了。",
            firstUsage: .phrase("a housing shortage", translation: "住宅短缺")
        ),
        .init(
            id: "demo-28", word: "consensus", aliases: ["consensuses"],
            partOfSpeech: "名詞", meaning: "共識",
            example: "The class finally reached a consensus on where to go.",
            translation: "全班終於對要去哪裡達成了共識。",
            firstUsage: .phrase("reach a consensus", translation: "達成共識")
        ),
        .init(
            id: "demo-29", word: "predict", aliases: ["predicts", "predicted", "predicting"],
            partOfSpeech: "動詞", meaning: "預測",
            example: "Can you predict which seed will sprout first?",
            translation: "你能預測哪顆種子會先發芽嗎？",
            firstUsage: .example
        ),
        .init(
            id: "demo-30", word: "absorb", aliases: ["absorbs", "absorbed", "absorbing"],
            partOfSpeech: "動詞", meaning: "吸收",
            example: "Dark surfaces absorb more sunlight than light ones.",
            translation: "深色表面比淺色表面吸收更多陽光。"
        ),
        .init(
            id: "demo-31", word: "detect", aliases: ["detects", "detected", "detecting"],
            partOfSpeech: "動詞", meaning: "偵測到",
            example: "The sensor detected a small gas leak.",
            translation: "感測器偵測到少量瓦斯外洩。"
        ),
        .init(
            id: "demo-32", word: "preserve", aliases: ["preserves", "preserved", "preserving"],
            partOfSpeech: "動詞", meaning: "保存",
            example: "The museum uses special boxes to preserve old letters.",
            translation: "博物館用特製的盒子保存舊信件。"
        ),
        .init(
            id: "demo-33", word: "restrict", aliases: ["restricts", "restricted", "restricting"],
            partOfSpeech: "動詞", meaning: "限制",
            example: "The park restricts the number of visitors each day.",
            translation: "園方限制每天的入園人數。"
        ),
        .init(
            id: "demo-34", word: "persuade", aliases: ["persuades", "persuaded", "persuading"],
            partOfSpeech: "動詞", meaning: "說服",
            example: "My teammates persuaded me to enter the race.",
            translation: "隊友說服我報名參加賽跑。",
            firstUsage: .phrase("persuade a friend to join", translation: "說服朋友加入")
        ),
        .init(
            id: "demo-35", word: "participate", aliases: ["participates", "participated", "participating"],
            partOfSpeech: "動詞", meaning: "參與",
            example: "Over a hundred students participated in the survey.",
            translation: "超過一百名學生參與了這項調查。",
            firstUsage: .phrase("participate in a discussion", translation: "參與討論")
        ),
        .init(
            id: "demo-36", word: "distribute", aliases: ["distributes", "distributed", "distributing"],
            partOfSpeech: "動詞", meaning: "分發",
            example: "Volunteers distributed blankets to families at the shelter.",
            translation: "志工把毛毯分發給收容所裡的各個家庭。"
        ),
        .init(
            id: "demo-37", word: "overcome", aliases: ["overcomes", "overcame", "overcoming"],
            partOfSpeech: "動詞", meaning: "克服",
            example: "Drama class helped me overcome my fear of speaking in public.",
            translation: "戲劇課幫助我克服了在眾人面前說話的恐懼。"
        ),
        .init(
            id: "demo-38", word: "withdraw", aliases: ["withdraws", "withdrew", "withdrawn", "withdrawing"],
            partOfSpeech: "動詞", meaning: "退出",
            example: "She withdrew from the tournament after injuring her knee.",
            translation: "她膝蓋受傷後便退出了錦標賽。",
            firstUsage: .phrase("withdraw from a course", translation: "退選一門課")
        ),
        .init(
            id: "demo-39", word: "forbid", aliases: ["forbids", "forbade", "forbidden", "forbidding"],
            partOfSpeech: "動詞", meaning: "禁止",
            example: "The rules forbid the use of calculators during the exam.",
            translation: "考試規則禁止考生在考試期間使用計算機。"
        ),
        .init(
            id: "demo-40", word: "distinguish", aliases: ["distinguishes", "distinguished", "distinguishing"],
            partOfSpeech: "動詞", meaning: "分辨",
            example: "I can distinguish the twins by their voices.",
            translation: "我聽聲音就能分辨這對雙胞胎。",
            firstUsage: .phrase("distinguish fact from opinion", translation: "分辨事實與意見")
        ),
        .init(
            id: "demo-41", word: "accurate", aliases: [],
            partOfSpeech: "形容詞", meaning: "準確的",
            example: "We need an accurate count of the students on the bus.",
            translation: "我們需要準確清點車上的學生人數。",
            firstUsage: .phrase("an accurate measurement", translation: "準確的測量結果")
        ),
        .init(
            id: "demo-42", word: "renewable", aliases: [],
            partOfSpeech: "形容詞", meaning: "可再生的",
            example: "The island gets most of its electricity from renewable sources.",
            translation: "島上大部分的電力來自再生能源。",
            firstUsage: .phrase("renewable energy", translation: "再生能源")
        ),
        .init(
            id: "demo-43", word: "temporary", aliases: [],
            partOfSpeech: "形容詞", meaning: "暫時的",
            example: "We used the gym as a temporary classroom.",
            translation: "我們暫時把體育館當作教室。"
        ),
        .init(
            id: "demo-44", word: "mandatory", aliases: [],
            partOfSpeech: "形容詞", meaning: "強制性的",
            example: "Safety training is mandatory for all new employees.",
            translation: "所有新進員工都必須接受安全訓練。"
        ),
        .init(
            id: "demo-45", word: "fragile", aliases: [],
            partOfSpeech: "形容詞", meaning: "易碎的",
            example: "We wrapped each fragile bowl in a towel.",
            translation: "我們把每個易碎的碗都用毛巾包好。"
        ),
        .init(
            id: "demo-46", word: "reluctant", aliases: [],
            partOfSpeech: "形容詞", meaning: "不情願的",
            example: "I was reluctant to share my first draft with the class.",
            translation: "我不太願意讓全班看我的初稿。",
            firstUsage: .phrase("reluctant to admit a mistake", translation: "不願承認錯誤")
        ),
        .init(
            id: "demo-47", word: "available", aliases: [],
            partOfSpeech: "形容詞", meaning: "可供使用的",
            example: "Are any computers available in the library?",
            translation: "圖書館還有電腦可以用嗎？"
        ),
        .init(
            id: "demo-48", word: "efficient", aliases: [],
            partOfSpeech: "形容詞", meaning: "有效率的",
            example: "We found a more efficient way to sort the books.",
            translation: "我們找到了更有效率的圖書分類方法。"
        ),
        .init(
            id: "demo-49", word: "remote", aliases: ["remoter", "remotest"],
            partOfSpeech: "形容詞", meaning: "偏遠的",
            example: "A mobile clinic visits this remote village twice a month.",
            translation: "巡迴醫療車每個月到這座偏遠的村莊看診兩次。"
        ),
        .init(
            id: "demo-50", word: "immune", aliases: [],
            partOfSpeech: "形容詞", meaning: "有免疫力的",
            example: "The tests showed that I was immune to measles.",
            translation: "檢驗結果顯示我對麻疹有免疫力。",
            firstUsage: .phrase("immune to a virus", translation: "對某種病毒有免疫力")
        ),
        .init(
            id: "demo-51", word: "annual", aliases: [],
            partOfSpeech: "形容詞", meaning: "每年一次的",
            example: "Our annual science fair takes place in May.",
            translation: "我們一年一度的科展在五月舉行。"
        ),
        .init(
            id: "demo-52", word: "affordable", aliases: [],
            partOfSpeech: "形容詞", meaning: "價格負擔得起的",
            example: "Students need affordable housing near campus.",
            translation: "學生需要在學校附近找到租金負擔得起的住處。"
        ),
        .init(
            id: "demo-53", word: "gradually", aliases: [],
            partOfSpeech: "副詞", meaning: "逐漸地",
            example: "The sky gradually turned pink as the sun rose.",
            translation: "太陽升起時，天空漸漸變成粉紅色。"
        ),
        .init(
            id: "demo-54", word: "approximately", aliases: [],
            partOfSpeech: "副詞", meaning: "大約",
            example: "The trail is approximately six kilometers long.",
            translation: "這條步道全長約六公里。"
        ),
        .init(
            id: "demo-55", word: "deliberately", aliases: [],
            partOfSpeech: "副詞", meaning: "故意地",
            example: "Our teacher deliberately left one error for us to find.",
            translation: "老師故意留了一個錯誤讓我們找。"
        ),
        .init(
            id: "demo-56", word: "rarely", aliases: [],
            partOfSpeech: "副詞", meaning: "很少",
            example: "It rarely snows in this coastal town.",
            translation: "這座海邊小鎮很少下雪。"
        ),
        .init(
            id: "demo-57", word: "independently", aliases: [],
            partOfSpeech: "副詞", meaning: "獨立地",
            example: "Each student solved the puzzle independently.",
            translation: "每位學生都獨立解開了這道謎題。"
        ),
        .init(
            id: "demo-58", word: "run out of", aliases: ["runs out of", "ran out of", "running out of"],
            partOfSpeech: "片語動詞", meaning: "用完",
            example: "We ran out of paint halfway through the mural.",
            translation: "壁畫才畫到一半，我們就把顏料用完了。",
            firstUsage: .phrase("run out of time", translation: "時間用完")
        ),
        .init(
            id: "demo-59", word: "carry out", aliases: ["carries out", "carried out", "carrying out"],
            partOfSpeech: "片語動詞", meaning: "執行",
            example: "The team carried out a safety check before the flight.",
            translation: "團隊在起飛前執行了安全檢查。",
            firstUsage: .phrase("carry out a plan", translation: "執行計畫")
        ),
        .init(
            id: "demo-60", word: "come across", aliases: ["comes across", "came across", "coming across"],
            partOfSpeech: "片語動詞", meaning: "偶然發現",
            example: "I came across an old map while cleaning the attic.",
            translation: "我整理閣樓時，無意間發現了一張舊地圖。"
        ),
        .init(
            id: "demo-61", word: "catch up with", aliases: ["catches up with", "caught up with", "catching up with"],
            partOfSpeech: "片語動詞", meaning: "追上",
            example: "I had to run to catch up with the group.",
            translation: "我得跑起來才能追上大家。",
            firstUsage: .example
        ),
        .init(
            id: "demo-62", word: "rule out", aliases: ["rules out", "ruled out", "ruling out"],
            partOfSpeech: "片語動詞", meaning: "排除可能性",
            example: "The police ruled out theft after reviewing the video.",
            translation: "警方看過影片後，排除了失竊的可能性。",
            firstUsage: .phrase("rule out human error", translation: "排除人為疏失的可能性")
        ),
    ]
}
#endif
