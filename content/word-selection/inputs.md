# 選詞的輸入與重現方式

## 詞頻及詞形資料

| 輸入 | 版本與來源 | 授權 | SHA-256 |
| --- | --- | --- | --- |
| wordfreq 原始發行檔 | [wordfreq 3.1.1](https://pypi.org/project/wordfreq/3.1.1/)，[PyPI `wordfreq-3.1.1.tar.gz`](https://files.pythonhosted.org/packages/4c/cd/9581ff0ea2c581012d0caae4bba024f3ff6b46e030a55ddec1ce545e2caf/wordfreq-3.1.1.tar.gz) | [資料 CC BY-SA 4.0](../../docs/dictionary-license.md)，程式碼 Apache-2.0 | `7943098975f25c2a70e1151ee5a62083b14a5f86f6cc5703cc9526f716ceb408` |
| wordfreq 英文 large 資料 | 發行檔內的 `wordfreq/data/large_en.msgpack.gz` | CC BY-SA 4.0 | `dffae8066b78dce0a6667cf5f58e567054f902674667090a7ac8a8a44628b05c` |
| `wordfreq_top25000.tsv` | 從上述檔案取前 25,000 列，表頭 `rank`, `word`, `band_cb`，欄以 tab 分隔、UTF-8、LF | CC BY-SA 4.0 | `aacbe37cb0caaa48dd7ffc48d6726fd9988de2ff62e3d884fd8879e12d4c33bb` |
| S16 | [Open English WordNet Team 與 Princeton University，Open English WordNet 2026 JSON](https://github.com/globalwordnet/english-wordnet/releases/download/2026-edition/english-wordnet-2026-json.zip) | [CC BY 4.0](../sources/licenses/S16.md)，[Princeton WordNet 聲明（S17）](../sources/licenses/S17.md) | `126d271824ccfb57a991bbdfdf4d73b2662bda54b461a010b1aed83eb2a04597` |
| S28 | [English Wiktionary 貢獻者，2026-10-01 資料庫快照，Kaikki.org 2026-10-30 擷取](https://kaikki.org/dictionary/English/kaikki.org-dictionary-English.jsonl.gz) | [CC BY-SA 4.0](../sources/licenses/S28.md) | `4d03b6cba283744756c57ff661c2c6cbfe34fcf8ff513a966576cf7d97e91a99` |

S28 的公開下載網址會輪替，重現須使用同一快照。詞頻表以 cBpack 標頭後的資料依序展開：先按原檔 0 起算的 `band_cb`、再照該級距內的原有順序，`rank` 從 1 起算。可用 wordfreq 3.1.1 的 `enumerate(get_frequency_list("en", "large"))` 取得同一級距與詞序。

## 大考中心試題

[學測一般試題](https://www.ceec.edu.tw/xmfile?xsmsid=0J052424829869345634)有民國 83–115 學年度英文一般正式試題，共 33 份。
[指考／分科測驗一般試題](https://www.ceec.edu.tw/xmfile?xsmsid=0J052427633128416650)有 91–110 學年度指考英文一般正式試題，共 20 份；111–115 學年度分科測驗無英文考科。
取兩個索引中每學年度的正式一般考卷，不採補考或特殊試題。共 53 份、跨 33 個學年度，2026-12-27 從大考中心網站取得。

[exams.tsv](exams.tsv) 逐份列出考試、民國學年度、官方網址、PDF 原檔與擷取文字的 SHA-256。考題依[臺灣著作權法第 9 條第 1 項第 5 款](https://law.moj.gov.tw/LawClass/LawSingle.aspx?pcode=J0070017&flno=9)不得為著作權標的；其中引用的第三方作品可能另有權利。公開紀錄只列來源與個別詞首，不收錄試卷、篇章、題目或文字擷取檔。

將 PDF 按 `<exam>-<year>.pdf` 命名，檢查 `pdf_sha256`，存於本機未追蹤的資料目錄。
本次使用 macOS 26.6（25G72）的 PDFKit；將下面的擷取指令碼存於資料目錄之外，再以 `xcrun swift <script.swift> <papers-directory>/*.pdf` 產生同名 `.txt`。

```swift
import Foundation
import PDFKit

for path in CommandLine.arguments.dropFirst() {
    let url = URL(fileURLWithPath: path)
    guard let pdf = PDFDocument(url: url), pdf.pageCount > 0 else {
        fatalError("Unreadable PDF: \(url.lastPathComponent)")
    }
    let pages = (0..<pdf.pageCount).map { pdf.page(at: $0)?.string ?? "" }
    try pages.joined(separator: "\n\u{000C}\n").write(
        to: url.deletingPathExtension().appendingPathExtension("txt"),
        atomically: true,
        encoding: .utf8
    )
}
```

## 兩階段執行

選詞在倉庫之外的空目錄執行。該目錄只放 `tools/ContentKit/select_vocabulary.py` 的副本、上表的 `wordfreq_top25000.tsv`、`S16`、`S28`、`exams.tsv`、以及 `papers/` 內經雜湊驗證的 `.txt`。沒有 S01、覆蓋表、識別碼帳本、詞庫、詞彙包、稿件批次或 `lexical.json`。

```sh
python3 -I select_vocabulary.py select \
  --frequency wordfreq_top25000.tsv --wordnet S16 --wiktionary S28 \
  --exams exams.tsv --exam-texts papers --out selected.tsv
```

得到 `selected.tsv` 後放回 `content/word-selection/`。比較是另一個指令，只有這一步讀取既有詞庫：

```sh
python3 -I tools/ContentKit/select_vocabulary.py compare \
  --selection content/word-selection/selected.tsv --dictionary content/vocabulary/dictionary.jsonl \
  --out content/word-selection/comparison.tsv
```

本次用 Python 3.15.3 獨立執行選詞兩次，`cmp` 確認輸出完全相同。比較所用詞庫為 `origin/main` 的 `6b8883b` 版本，沒有改寫詞庫。

| 檔案 | SHA-256 |
| --- | --- |
| `exams.tsv` | `c3934d04731a5eb4fefe658e5fe5b63bb954444b5342c4d8dc99d6c824bdd535` |
| `selected.tsv` | `cfa39d3c75fe18a50b6df119b427401ec9e2048ddfa50b4d80fe7539d123ba1e` |
| `content/vocabulary/dictionary.jsonl`（僅比較） | `4f4ef0d5874f0eabbec060c26a2d8b2f818cd4fc6da4ebcc958dcc5c4c1e9a68` |
| `comparison.tsv` | `c29235993fb93aa86ea5d97c7b7c32c804f8d8d5b71c65254daa75cfbe64efb9` |
