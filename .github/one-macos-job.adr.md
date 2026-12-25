# 一般 CI 最多使用一台 macOS 執行器

Date: 2026-12-25
Source: user

「合併一台並且讓大部分東西可以在linux跑完」。一般 PR 至多使用一台 macOS 執行器，能在 Linux 執行的檢查移到 Ubuntu。合併後仍執行 Linux 檢查；只有能確認 PR 的必要檢查已通過，且 PR head 與合併後的樹相同時，才能省略重複的 macOS 檢查。無法確認就執行。
