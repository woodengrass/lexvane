import SwiftUI

enum ReportTarget {
    case missing(String)
    case entry(StudyWord)
    case question(StudyWord)

    var issues: [String] {
        switch self {
        case .missing: ["未收錄", "找不到詞形", "其他"]
        case .entry: ["詞義或詞性", "例句或翻譯", "拼字或詞形", "其他"]
        case .question: ["題意不清", "選項或正解", "解析", "其他"]
        }
    }

    func text(version: String, issue: String, note: String) -> String {
        let item = switch self {
        case .missing(let term): "缺詞：\(term)"
        case .entry(let word): "詞條：\(word.word)（\(word.id)）"
        case .question(let word): "題目：\(word.id)"
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return "lexvane｜\(issue)\n\(item)\n詞庫版本：\(version)" + (trimmed.isEmpty ? "" : "\n備註：\(trimmed)")
    }
}

struct ReportButton: View {
    let target: ReportTarget
    let version: String
    var title = "回報內容錯誤"
    @State private var showing = false

    var body: some View {
        Button(title, systemImage: "flag") { showing = true }
            .sheet(isPresented: $showing) {
                ReportView(target: target, version: version)
            }
    }
}

private struct ReportView: View {
    let target: ReportTarget
    let version: String
    @Environment(\.dismiss) private var dismiss
    @State private var issue = 0
    @State private var note = ""
    @State private var copied = false

    var body: some View {
        let text = target.text(version: version, issue: target.issues[issue], note: note)
        NavigationStack {
            Form {
                Section {
                    Picker("問題類型", selection: $issue) {
                        ForEach(target.issues.indices, id: \.self) { Text(target.issues[$0]) }
                    }
                    TextField("備註（選填）", text: $note, axis: .vertical)
                        .lineLimit(2...5)
                } footer: {
                    Text("請勿填寫姓名、學校或其他個人資料。")
                }
                Section("回報預覽") {
                    Text(text).fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    ShareLink(item: text) { Label("分享回報", systemImage: "square.and.arrow.up") }
                    Button(copied ? "已複製" : "複製回報", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        UIPasteboard.general.string = text
                        copied = true
                    }
                } footer: {
                    Text("請確認預覽內容，再自行分享或複製。App 不會自動送出。")
                }
            }
            .onChange(of: text) { copied = false }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("回報內容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("關閉") { dismiss() } }
        }
    }
}
