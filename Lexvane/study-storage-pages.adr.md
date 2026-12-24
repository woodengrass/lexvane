# 練習紀錄的 SQLite 頁面用 2 KiB

Date: 2026-12-25
Source: agent

## Need
同一份三年、109,500 題的練習紀錄，含快照的資料庫控制在約 20 MB 以內。
## Tried
- macOS SQLite，同一份資料 VACUUM 後，4 KiB 頁面佔 21,610,496 位元組；8 KiB 佔 25,468,928。事件表有效資料只有 11,047,933 位元組。
- 空檔案在 BEGIN IMMEDIATE 後才指定 page_size=2048，建表後仍為 4096。
## Decision
開啟新連線時先指定 2 KiB，舊檔離開 WAL 後再 VACUUM。同一份資料用 2 KiB 佔 18,888,704 位元組。
## Revisit when
紀錄分批方式、編碼或 SQLite 儲存格式改變時，重新量測實際檔案。
