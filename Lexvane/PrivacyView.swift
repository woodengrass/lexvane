import SwiftUI

struct PrivacyView: View {
    private var policyURL: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "LexvanePrivacyPolicyURL") as? String,
              let url = URL(string: value, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    private var contactURL: URL? {
        guard let email = Bundle.main.object(forInfoDictionaryKey: "LexvanePrivacyContact") as? String,
              email.wholeMatch(of: #/[A-Za-z0-9_+-]+(?:\.[A-Za-z0-9_+-]+)*@(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}/#) != nil
        else { return nil }
        return URL(string: "mailto:\(email)")
    }

    var body: some View {
        List {
            Section("留在 iPhone 的資料") {
                Text("查字、練習和規劃考試都能離線使用，無須登入或回報。Lexvane 不會自動上傳學習紀錄或統計資料，也不會跨 App 或網站追蹤你。")
                Text("查詢紀錄、詞彙清單、考試與時間設定、看過的題目、翻卡、自評、作答和耗時都存在本機。App 用這些資料估算時間、調整記憶參數和安排複習。")
            }
            Section("備份與刪除") {
                Text("匯出的備份含查詢與學習紀錄，未加密，大小上限為 256 MiB。請妥善保管，只還原自己的備份。依系統設定，iOS 也可能備份 App 資料。還原舊備份可能帶回已刪除的紀錄。")
                Text("在「字典」左上角開啟「設定」，選「清除查詢紀錄」可保留學習進度；選「清除個人資料」則會連學習進度一起刪除。兩者都會保留內建詞庫。匯出檔、系統備份和分享副本須另到各儲存位置刪除，已送達的回報也須另行處理。")
            }
            Section("由你決定是否回報") {
                if let endpoint = ReportPost.endpoint {
                    if endpoint.scheme == "https" {
                        if endpoint.path.hasPrefix("/beta/") {
                            Text("按「送出」才會透過 HTTPS 傳到 Lexvane 測試區，供測試回報功能和查核詞庫。測試區與正式區分開儲存。")
                        } else {
                            Text("按「送出」才會透過 HTTPS 傳到 Lexvane 正式區，供內容維護人員查核、更正及補詞。")
                        }
                    } else {
                        Text("按「送出」只會傳到本機測試服務。")
                    }
                    Text("每筆內容回報包含回報類別、錯誤類型、詞庫版本、選填備註（最多 \(ReportTarget.noteLimit) 字）及隨機產生的單次回報編號。")
                    Text("缺詞回報會附上單字或短片語，詞條回報會附上詞條編號。練習回報會附上題型、翻譯方向，以及題目與選項編號或題幹文字。")
                    Text("不會自動附上答案、其他查詢紀錄、清單、考試名稱、聯絡資料或裝置識別碼。離線或失敗時不會自動補送。若無法確認收件，回報仍可能已送達。")
                    Text("收件成功後，請在關閉畫面前複製並保存回報編號，作為收據。服務也用這個編號避免重複收件。")
                } else {
                    Text("內容錯誤回報的「送出」會開啟系統分享，由你選擇收件人或取消。分享文字含錯誤類型、相關詞語或題目資料、詞庫版本與選填備註。")
                }
                Text("搖晃手機或在設定選「回報問題」，可向 Lexvane 開發者反映 App 問題。按「送出」才會傳送你的說明、隨機回報編號、App 與 iOS 版本、組建號、裝置型號（非識別碼）及畫面類別；學習作答畫面也會附題號。")
                Text("搖晃會附上當下的 App 截圖，可能含畫面上可見的個資，送出前可移除。從設定開啟時沒有截圖。不會附上其他畫面的文字或學習紀錄。送出失敗不會自動重送，可手動重試或透過系統分享。")
                if ReportPost.endpoint == nil {
                    Text("問題回報使用 HTTPS 直送正式區。收到後可保存畫面上顯示的回報編號作為收據。")
                }
                Text("回報內容可能讓人認出你，無法保證匿名。請勿填寫自己或他人的姓名、學校、電話等個資。若你未成年，請先和家長或法定代理人一起閱讀，回報或分享前先取得同意。")
            }
            if BugReport.endpoint.scheme == "https" {
                Section("回報的處理與保存") {
                    Text("Cloudflare 會用來源 IP 位址限制回報頻率，防止濫用。回報表只存編號、內容和收件時間，不另存來源 IP。Cloudflare 可能在臺灣以外處理或儲存資料。")
                    Text("回報自收件起滿 90 天後，由每日排程清除到期資料。這個期限只適用於回報表，服務商可能另有連線或安全紀錄。")
                }
            }
            Section("外部查字與分享") {
                Text("點「到 Cambridge 查詢」會開啟含查詢詞的網址。網站可收到查詢詞和 IP 位址，並依其政策處理。")
                Text("複製的文字會進入剪貼簿。分享服務和收件人可能看到你的帳號並保留副本。複製或開啟分享面板不代表 Lexvane 已收件。")
            }
            Section("隱私政策與聯絡方式") {
                if let policyURL {
                    Link("開啟隱私政策", destination: policyURL)
                } else {
                    Text("尚未提供公開的隱私政策網址。")
                }
                if let contactURL {
                    Text("如要刪除已直送的回報，請以「刪除回報」為主旨，附上收據中的回報編號，並註明正式區或測試區。請勿附上學習備份或身分證件。")
                    Link("寄信給隱私聯絡窗口：\(contactURL.path)", destination: contactURL)
                } else {
                    Text("尚未提供隱私聯絡與回報刪除請求窗口。")
                }
            }
        }
        .lineLimit(nil)
        .navigationTitle("隱私與資料")
        .navigationBarTitleDisplayMode(.inline)
    }
}
