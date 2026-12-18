import SwiftUI

enum ReportTarget {
    case missing(String)
    case entry(StudyWord)
    case question(Exercise)
    case prompt(Exercise)

    var issues: [String] {
        switch self {
        case .missing: ["未收錄", "找不到詞形", "其他"]
        case .entry: ["詞義或詞性", "例句或翻譯", "拼字或詞形", "其他"]
        case .question: ["題意不清", "選項或正解", "其他"]
        case .prompt(let exercise):
            exercise.mode == .card ? ReportTarget.entry(exercise.entry).issues : ReportTarget.question(exercise).issues
        }
    }

    static let noteLimit = 300

    fileprivate var missingTerm: String? {
        guard case .missing(let input) = self else { return nil }
        let term = input.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard term.utf8.count <= 60,
              term.wholeMatch(of: #/[A-Za-z]+(?:[-' ][A-Za-z]+)*/#) != nil,
              term.split(separator: " ").count <= 4 else { return nil }
        return term
    }

    var cambridgeURL: URL? {
        guard let missingTerm else { return nil }
        var components = URLComponents(string: "https://dictionary.cambridge.org/search/english-chinese-traditional/direct/")
        components?.queryItems = [URLQueryItem(name: "q", value: missingTerm)]
        return components?.url
    }

    func text(version: String, issue: String, note: String) -> String? {
        guard note.count <= Self.noteLimit else { return nil }
        let item: String
        switch self {
        case .missing:
            guard let missingTerm else { return nil }
            item = "缺詞：\(missingTerm)"
        case .entry(let word): item = "詞條：\(word.word)（\(word.id)）"
        case .prompt(let exercise):
            let mode = switch exercise.mode {
            case .card: "單字卡"
            case .choice: "選擇題"
            case .delayed: "延遲顯示選項的選擇題"
            }
            let direction = exercise.direction == .englishToChinese ? "英翻中" : "中翻英"
            item = "題目：\(exercise.prompt)（\(mode)・\(direction)）"
        case .question(let exercise):
            let options = exercise.options.map(\.id).joined(separator: ",")
            item = "題目：\(exercise.entry.id)｜\(exercise.mode.rawValue)｜\(exercise.direction.rawValue)\n選項：\(options)"
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return "lexvane｜\(issue)\n\(item)\n詞庫版本：\(version)" + (trimmed.isEmpty ? "" : "\n備註：\(trimmed)")
    }
}

struct ReportFlag: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "flag")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(title))
    }
}

struct ReportButton: View {
    let target: ReportTarget
    let version: String
    var title = "回報內容錯誤"
    @State private var showing = false

    var body: some View {
        if case .missing = target, target.missingTerm == nil {
            Text("一次只能回報一個英文單字或短片語（最多 4 個詞、60 字元）。清單請用「批次加入」，每行一個。")
                .font(.footnote)
        } else {
            Group {
                if case .entry = target {
                    ReportFlag(title: title) { showing = true }
                } else {
                    Button(title, systemImage: "flag") { showing = true }
                }
            }
            .sheet(isPresented: $showing) {
                ReportView(target: target, version: version)
            }
        }
    }
}

struct ReportView: View {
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
                    Text("備註 \(note.count) / \(ReportTarget.noteLimit) 字。請勿填寫姓名、學校或其他個人資料。")
                    if note.count > ReportTarget.noteLimit {
                        Text("備註過長，請縮短後再分享或複製。").foregroundStyle(.red)
                    }
                }
                if let text {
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
                        Text("分享可能揭露寄件者姓名或帳號。請先確認預覽內容，App 不會自動送出。")
                    }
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
