## Project Commands

- 完整檢查：`make check`（自選 iOS 18+ iPhone 模擬器，可用 `make check UDID=<UDID>` 指定）
- 等待 PR 檢查：`gh pr checks <number> --watch --fail-fast`
- 設定開發者目錄：`export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`
- 列出可用模擬器：`xcrun simctl list devices available`
- 設定模擬器 UDID（可換可用 iPhone）：`export UDID=9435BA6D-674B-42F0-A060-AC1FB0A28B81`
- 測試 App：`xcodebuild -scheme Lexvane -destination "platform=iOS Simulator,id=$UDID" -derivedDataPath .agent/build test`
- 啟動模擬器：`xcrun simctl boot "$UDID"`
- 安裝 App：`xcrun simctl install "$UDID" .agent/build/Build/Products/Debug-iphonesimulator/Lexvane.app`
- 啟動 App：`xcrun simctl launch "$UDID" app.lexvane`
- 結束 App：`xcrun simctl terminate "$UDID" app.lexvane`
- 關閉模擬器：`xcrun simctl shutdown "$UDID"`
- 初次開啟：字典與範例詞即 ready
- 測試 ContentKit：`xcrun swift test --package-path tools/ContentKit`
- 測試 ProvenanceRepair：`xcrun swift test --package-path tools/ProvenanceRepair`
- 編譯長期學習模擬：`xcrun swiftc -O -D LEARNING_SIMULATION Lexvane/{Study,SQLiteProbeStore,DailyPlan,Exercise,Memory,Personalization,Duration,Planning,Exams,Insights,Forecast}.swift LexvaneTests/Simulation.swift tools/LearningSimulation/main.swift -o .agent/learning-simulation`
- 執行固定種子等時對照：`.agent/learning-simulation`
