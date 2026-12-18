#if DEBUG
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
            prompt: "With water pouring into the ship, the captain ordered everyone to ____ it and get into the lifeboats.",
            options: ["inspect", "abandon", "steer", "anchor"],
            explanation: "船艙進水，船長要大家搭救生艇離開。abandon ship 是「棄船」；anchor 則是下錨讓船停在原地。"
        ),
        .init(
            id: "demo-02",
            word: "borrow",
            aliases: ["borrows", "borrowed", "borrowing"],
            partOfSpeech: "動詞",
            meaning: "借入；借用",
            example: "I borrowed a novel from the school library.",
            translation: "我向學校圖書館借了一本小說。",
            prompt: "I left my ruler at home. Can I ____ yours for a minute? I'll give it right back.",
            options: ["lend", "return", "trade", "borrow"],
            explanation: "說話者想借來用一下就歸還，所以用 borrow。若換成尺的主人說「我可以借你」，就用「I can lend it to you.」"
        ),
        .init(
            id: "demo-03",
            word: "clarify",
            aliases: ["clarifies", "clarified", "clarifying"],
            partOfSpeech: "動詞",
            meaning: "澄清；說明清楚",
            example: "A simple diagram helped clarify how the engine works.",
            translation: "一張簡單的示意圖讓人更清楚引擎的運作原理。",
            prompt: "The deadline says 'Friday at twelve.' Could you ____ whether that means noon or midnight?",
            options: ["clarify", "predict", "doubt", "debate"],
            explanation: "星期五十二點有兩種解讀，提問者想請對方說清楚。clarify whether 用來釐清疑問；predict 是預測還沒發生的事。"
        ),
        .init(
            id: "demo-04",
            word: "compare",
            aliases: ["compares", "compared", "comparing"],
            partOfSpeech: "動詞",
            meaning: "比較；對照",
            example: "We compared train fares before buying our tickets.",
            translation: "我們買票前先比較了火車票價。",
            prompt: "To spot the differences between the two maps, place them side by side and ____ them street by street.",
            options: ["copy", "fold", "compare", "label"],
            explanation: "把兩張地圖並排，逐條街找出差異，就是 compare。label 是在圖上標註名稱，光靠標註無法看出兩張圖哪裡不同。"
        ),
        .init(
            id: "demo-05",
            word: "donate",
            aliases: ["donates", "donated", "donating"],
            partOfSpeech: "動詞",
            meaning: "捐贈；捐款",
            example: "My sister donates blood twice a year.",
            translation: "我姊姊每年捐血兩次。",
            prompt: "The shelter needs blankets. We'd like to ____ our spare ones to the shelter as a gift, with no payment or return expected.",
            options: ["rent", "sell", "lend", "donate"],
            explanation: "多出的毯子要無償送給收容所，用 donate A to B。lend 也可能不收費，但借出去的東西通常要還。"
        ),
        .init(
            id: "demo-06",
            word: "expand",
            aliases: ["expands", "expanded", "expanding"],
            partOfSpeech: "動詞",
            meaning: "擴大；膨脹",
            example: "Most metals expand when heated.",
            translation: "大多數金屬受熱時會膨脹。",
            prompt: "Six new teams will join next season, so the league will ____ from four teams to ten.",
            options: ["expand", "shrink", "recover", "withdraw"],
            explanation: "聯盟從四隊增加到十隊，規模變大，用 expand from A to B。shrink 方向相反，表示規模縮小。"
        ),
        .init(
            id: "demo-07",
            word: "hesitate",
            aliases: ["hesitates", "hesitated", "hesitating"],
            partOfSpeech: "動詞",
            meaning: "猶豫；遲疑",
            example: "I hesitated before opening the envelope.",
            translation: "我猶豫了一下才拆開信封。",
            prompt: "Even when I know the answer, I sometimes ____ to raise my hand because I'm afraid my classmates might laugh.",
            options: ["rush", "hesitate", "volunteer", "offer"],
            explanation: "明明知道答案，卻怕被同學笑而遲遲不敢舉手。hesitate to do something 表示猶豫要不要做某事；rush to 則是急著去做。"
        ),
        .init(
            id: "demo-08",
            word: "look after",
            aliases: ["looks after", "looked after", "looking after"],
            partOfSpeech: "片語動詞",
            meaning: "照顧；照料",
            example: "My uncle looked after me when I had the flu.",
            translation: "我得流感時，舅舅照顧我。",
            prompt: "Could you ____ my cat while I'm away? She needs fresh water and two meals a day.",
            options: ["look for", "look into", "look after", "look up"],
            explanation: "每天換水、餵兩餐都是照料貓咪的工作。look after 是照顧；如果貓走失了，要去找牠，才用 look for。"
        ),
        .init(
            id: "demo-09",
            word: "postpone",
            aliases: ["postpones", "postponed", "postponing"],
            partOfSpeech: "動詞",
            meaning: "延後；延期",
            example: "The school postponed the sports day until next month.",
            translation: "學校把運動會延到下個月。",
            prompt: "Our guest speaker is ill, so we'll ____ today's talk until next Friday. Your tickets will still be valid.",
            options: ["postpone", "cancel", "shorten", "repeat"],
            explanation: "演講改到下週五，原票仍可使用。postpone an event until Friday 表示把活動延到星期五；cancel 表示取消。"
        ),
        .init(
            id: "demo-10",
            word: "reduce",
            aliases: ["reduces", "reduced", "reducing"],
            partOfSpeech: "動詞",
            meaning: "減少；降低",
            example: "Taking the bus to school reduced my travel costs.",
            translation: "搭公車上學降低了我的交通費。",
            prompt: "For a less sugary cake, ____ the amount of sugar from 100 grams to 60 grams.",
            options: ["double", "maintain", "increase", "reduce"],
            explanation: "糖從 100 克減到 60 克，用 reduce。注意 reduce to 60 grams 是減到 60 克，reduce by 60 grams 則是減少 60 克。"
        ),
        .init(
            id: "demo-11",
            word: "remind",
            aliases: ["reminds", "reminded", "reminding"],
            partOfSpeech: "動詞",
            meaning: "提醒；使想起",
            example: "The smell of warm bread reminds me of my grandmother.",
            translation: "熱麵包的香氣讓我想起奶奶。",
            prompt: "I often forget to lock the door. Could you ____ me to do it just before we leave?",
            options: ["remember", "remind", "allow", "teach"],
            explanation: "說話者會鎖門，只是常忘記，所以請別人提醒。remind me to lock the door 是提醒我鎖門；remember to lock the door 是自己記得鎖門。"
        ),
        .init(
            id: "demo-12",
            word: "repair",
            aliases: ["repairs", "repaired", "repairing"],
            partOfSpeech: "動詞",
            meaning: "修理；修補",
            example: "The city repaired the bridge after the typhoon.",
            translation: "颱風過後，市政府修好了那座橋。",
            prompt: "I want to keep my old watch. Can you ____ it so it runs again without replacing the whole watch?",
            options: ["inspect", "replace", "repair", "exchange"],
            explanation: "想保留原來的手錶，又要讓它恢復運轉，就請人 repair it。inspect 只是檢查，replace it 則是換掉整支手錶。"
        ),
    ]
}
#endif
