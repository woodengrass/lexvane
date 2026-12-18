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
            item = "題目：\(exercise.prompt)（\(exercise.reportDescription)）"
        case .question(let exercise):
            let options = exercise.options.map(\.id).joined(separator: ",")
            item = "題目：\(exercise.entry.id)｜\(exercise.mode.rawValue)｜\(exercise.direction.rawValue)\n選項：\(options)"
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return "lexvane｜\(issue)\n\(item)\n詞庫版本：\(version)" + (trimmed.isEmpty ? "" : "\n備註：\(trimmed)")
    }
}

private extension Exercise {
    var reportDescription: String {
        let type = switch mode {
        case .card: "單字卡"
        case .choice: "選擇題"
        case .delayed: "延遲顯示選項的選擇題"
        }
        let translation = direction == .englishToChinese ? "英翻中" : "中翻英"
        return "\(type)・\(translation)"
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
    var title = "回報錯誤"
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

    private func summary(_ title: String, type: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.title2.bold())
            Text("\(type) · 詞庫版本 \(version)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var reportItem: some View {
        switch target {
        case .missing:
            if let term = target.missingTerm {
                summary(term, type: "缺詞")
            }
        case .entry(let word):
            summary(word.word, type: "詞條")
            DisclosureGroup("附上的詞條編號") {
                Text(word.id).font(.footnote)
            }
        case .prompt(let exercise):
            summary(exercise.prompt, type: exercise.reportDescription)
        case .question(let exercise):
            summary(exercise.prompt, type: exercise.reportDescription)
            DisclosureGroup("附上的題目與選項編號") {
                Text("題目：\(exercise.entry.id)")
                Text("選項：\(exercise.options.map(\.id).joined(separator: "、"))")
            }
            .font(.subheadline)
        }
    }

    var body: some View {
        let text = target.text(version: version, issue: target.issues[issue], note: note)
        NavigationStack {
            Form {
                Section { reportItem }
                Section {
                    Picker("錯誤類型", selection: $issue) {
                        ForEach(target.issues.indices, id: \.self) { Text(target.issues[$0]) }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        LabeledContent("備註（選填）") {
                            Text("\(note.count) / \(ReportTarget.noteLimit) 字")
                                .font(.footnote.monospacedDigit())
                        }
                        TextField("備註（選填）", text: $note, prompt: Text("請描述哪裡有誤"), axis: .vertical)
                            .lineLimit(4...8)
                    }
                    .padding(.vertical, 6)
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if note.count > ReportTarget.noteLimit {
                            Text("備註過長，請刪減 \(note.count - ReportTarget.noteLimit) 字。")
                                .foregroundStyle(.red)
                        }
                        Text("請勿填寫姓名、學校或其他個資。")
                    }
                }
                Section {
                    ShareLink(item: text ?? "") {
                        Text("送出").font(.headline).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(text == nil)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                } footer: {
                    Text("點「送出」會開啟系統分享，由你選擇收件人或複製內容。分享時可能顯示你的姓名或帳號。")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("回報錯誤")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}
