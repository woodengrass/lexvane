import SwiftUI

struct PracticeView: View {
    let session: StudySession
    @State private var practicing = false
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                if !session.queue.isEmpty {
                    Section {
                        Button {
                            do {
                                if session.current == nil { try session.restart() }
                                practicing = true
                            } catch { failed = true }
                        } label: {
                            Label(action, systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    } footer: {
                        Text("範例練習 · 本輪已作答 \(session.index + (session.feedback == nil ? 0 : 1)) / \(session.queue.count) 題")
                    }
                    Section("已加入") {
                        ForEach(session.queue) { WordLabel(entry: $0) }
                    }
                }
            }
            .overlay {
                if session.queue.isEmpty {
                    ContentUnavailableView("還沒有學習單字", systemImage: "rectangle.stack",
                                           description: Text("到「字典」開啟詞條，點「加入學習」，或使用批次加入。"))
                }
            }
            .navigationTitle("學習")
            .navigationDestination(isPresented: $practicing) { QuizView(session: session) }
            .modifier(SaveFailure(showing: $failed))
        }
    }

    private var action: String {
        if session.current == nil { return "再練一次" }
        if session.feedback != nil { return "繼續看解析" }
        return session.index == 0 ? "開始練習" : "繼續練習"
    }
}

private struct QuizView: View {
    let session: StudySession
    @State private var selection: String?
    @State private var failed = false

    var body: some View {
        Group {
            if let entry = session.current {
                List {
                    Section("第 \(session.index + 1) 題，共 \(session.queue.count) 題") {
                        Text(entry.prompt).font(.title3).lineSpacing(4).padding(.vertical, 8)
                    }
                    if let answer = session.feedback {
                        Section {
                            Label(answer.correct ? "答對了" : "你選了 \(answer.choice)",
                                  systemImage: answer.correct ? "checkmark.circle.fill" : "xmark.circle")
                                .font(.headline)
                            VStack(alignment: .leading, spacing: 10) {
                                Text("正解：\(answer.question.word) · \(answer.question.meaning)").bold()
                                Text(answer.question.explanation).lineSpacing(4)
                            }
                            .padding(.vertical, 6)
                        }
                        Button(session.index + 1 == session.queue.count ? "完成練習" : "下一題") {
                            do {
                                try session.next()
                                selection = nil
                            } catch { failed = true }
                        }
                        ReportButton(target: .question(answer.question), version: answer.version, title: "回報題目錯誤")
                    } else {
                        Section("選出最適合的單字") {
                            ForEach(entry.options, id: \.self) { option in
                                Button {
                                    selection = option
                                } label: {
                                    HStack {
                                        Text(option).foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: selection == option ? "checkmark.circle.fill" : "circle")
                                            .accessibilityHidden(true)
                                    }
                                    .frame(minHeight: 32)
                                    .contentShape(Rectangle())
                                }
                                .accessibilityAddTraits(selection == option ? .isSelected : [])
                            }
                        }
                        Button("提交答案") {
                            guard let selection else { return }
                            do { try session.submit(selection, for: entry) } catch { failed = true }
                        }
                        .disabled(selection == nil)
                    }
                }
                .id(session.index)
            } else {
                ContentUnavailableView {
                    Label("本輪練習完成", systemImage: "checkmark.circle")
                } description: {
                    Text("已完成 \(session.queue.count) 題語境選詞。")
                } actions: {
                    Button("再練一次") {
                        do { try session.restart() } catch { failed = true }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("語境選詞")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(SaveFailure(showing: $failed))
    }
}
