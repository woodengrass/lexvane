import SwiftUI

enum PrivacyContact {
    static let policyURL: URL? = {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "LexvanePrivacyPolicyURL") as? String,
              let url = URL(string: value, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        return url
    }()

    static let email: URL? = {
        guard let address = Bundle.main.object(forInfoDictionaryKey: "LexvanePrivacyContact") as? String,
              address.wholeMatch(of: #/[A-Za-z0-9_+-]+(?:\.[A-Za-z0-9_+-]+)*@(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}/#) != nil
        else { return nil }
        return URL(string: "mailto:\(address)")
    }()
}

struct PrivacyView: View {
    var body: some View {
        List {
            Section {
                summary("留在 iPhone", "查詢、學習、考試與設定。不需帳號，沒有廣告或追蹤。", icon: "iphone")
                summary("由你送出回報", "點缺詞旗標或「回報全部」會立即傳送缺詞、詞庫版本和類型。其他回報在表單按「送出」；問題回報的截圖可移除。", icon: "paperplane")
                summary("回報保存 90 天", "只用於修正詞庫與排查問題。收據只留在本機，也會在 90 天後移除。", icon: "clock")
                summary("你的權利", "你或法定代理人可申請查閱、更正、停止使用或刪除回報。", icon: "hand.raised")
            }
            Section {
                PrivacyPolicyLink(title: "完整隱私權政策")
                if let contact = PrivacyContact.email {
                    Link(destination: contact) { Label("隱私聯絡信箱", systemImage: "envelope") }
                }
                NavigationLink("申請刪除回報") { ReportDeletionView() }
            }
        }
        .navigationTitle("隱私權政策")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func summary(_ title: String, _ detail: String, icon: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        } icon: {
            Image(systemName: icon)
        }
        .accessibilityElement(children: .combine)
    }
}

struct PrivacyPolicyLink: View {
    var title = "隱私權政策"

    var body: some View {
        if let policy = PrivacyContact.policyURL {
            Link(title, destination: policy)
        } else {
            #if DEBUG
            NavigationLink(title) { BundledPrivacyPolicyView() }
            #endif
        }
    }
}

#if DEBUG
private struct BundledPrivacyPolicyView: View {
    private let policy = Bundle.main.url(forResource: "privacy", withExtension: "md").flatMap {
        try? String(contentsOf: $0, encoding: .utf8)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let policy {
                    ForEach(Array(policy.components(separatedBy: "\n\n").enumerated()), id: \.offset) { _, block in
                        if block.hasPrefix("#") {
                            Text(block.drop(while: { $0 == "#" || $0 == " " }))
                                .font(.headline)
                                .accessibilityAddTraits(.isHeader)
                        } else {
                            Text((try? AttributedString(markdown: block, options: .init(
                                interpretedSyntax: .inlineOnlyPreservingWhitespace
                            ))) ?? AttributedString(block))
                        }
                    }
                } else {
                    Text("無法讀取隱私權政策。")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .textSelection(.enabled)
        }
        .navigationTitle("完整隱私權政策")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif

struct ReportDeletionView: View {
    var term: String? = nil
    @Environment(MissingReports.self) private var reports

    var body: some View {
        List {
            let receipts = reports.receipts(for: term)
            if !receipts.isEmpty {
                Section("回報收據") {
                    ForEach(receipts) { receipt in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(receipt.label).font(.headline)
                            HStack {
                                Text(receipt.kind.title)
                                Text(receipt.channel)
                            }
                            .foregroundStyle(.secondary)
                            if let date = receipt.date {
                                Text("\(ChineseDate.label(date, includingYear: true)) \(date.formatted(.dateTime.hour().minute().locale(ChineseDate.locale)))")
                                    .foregroundStyle(.secondary)
                            }
                            Text(receipt.id).textSelection(.enabled)
                            Button {
                                UIPasteboard.general.setItems([["public.utf8-plain-text": receipt.id]], options: [.localOnly: true])
                            } label: {
                                Label("複製回報編號", systemImage: "document.on.document")
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
            Section {
                Label("附上收據中的回報編號", systemImage: "number")
                Label("註明正式區或測試區", systemImage: "tray")
                if let contact = PrivacyContact.email {
                    Link(destination: contact.appending(queryItems: [URLQueryItem(name: "subject", value: "刪除回報")])) {
                        Label("寄出刪除申請", systemImage: "envelope")
                    }
                } else {
                    Text("尚未設定隱私聯絡信箱。").foregroundStyle(.secondary)
                }
            } footer: {
                Text("請勿附上身分證件或學習備份。")
            }
        }
        .navigationTitle(term == nil ? "申請刪除回報" : "已回報")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ReportPrivacyNotice: View {
    let summary: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(summary)
            Text("請勿填寫姓名、學校或其他個資。")
            PrivacyPolicyLink()
                .buttonStyle(.borderless)
                .foregroundStyle(.tint)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.leading)
    }
}
