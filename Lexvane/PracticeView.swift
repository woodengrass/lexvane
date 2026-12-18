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
                        if session.allPaused {
                            Text("所有題目已暫停。請到「字典」加入其他單字。")
                        } else {
                            Text("範例練習 · 本輪已作答 \(session.index + (session.feedback == nil ? 0 : 1)) / \(session.queue.count) 題")
                        }
                    }
                    Section("已加入") {
                        ForEach(session.queue) { WordLabel(entry: $0) }
                    }
                }
            }
            .overlay {
                if session.queue.isEmpty {
                    ContentUnavailableView(session.allPaused ? "所有題目已暫停" : "還沒有學習單字",
                                           systemImage: "rectangle.stack",
                                           description: Text("到「字典」開啟其他詞條，點「加入學習」，或使用批次加入。"))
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
        return session.index == 0 && session.selection == nil ? "開始練習" : "繼續練習"
    }
}

private struct QuizView: View {
    let session: StudySession
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingPause = false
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
                        Button(session.allPaused ? "返回學習" : session.index + 1 == session.queue.count ? "完成練習" : "下一題") {
                            do {
                                let returnToStudy = session.allPaused
                                try session.next()
                                if returnToStudy { dismiss() }
                            } catch { failed = true }
                        }
                        ReportButton(target: .question(answer.question), version: answer.version, title: "回報題目錯誤")
                        if session.paused.contains(entry.id) {
                            Label(session.allPaused ? "所有題目已暫停。請到「字典」加入其他單字。" : "這題已暫停，重練時會跳過。",
                                  systemImage: "pause.circle")
                        } else {
                            Button("暫停這題", systemImage: "pause.circle") { confirmingPause = true }
                                .confirmationDialog("暫停這題？", isPresented: $confirmingPause, titleVisibility: .visible) {
                                    Button("確認暫停", role: .destructive) {
                                        do { try session.pause(answer.question) } catch { failed = true }
                                    }
                                    Button("取消", role: .cancel) {}
                                } message: {
                                    Text("只在這台裝置生效。保留這次作答，重練時跳過這題，不算已掌握。")
                                }
                        }
                    } else {
                        Section("選出最適合的單字") {
                            ForEach(entry.options, id: \.self) { option in
                                Button {
                                    do { try session.select(option, for: entry) } catch { failed = true }
                                } label: {
                                    HStack {
                                        Text(option).foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: session.selection == option ? "checkmark.circle.fill" : "circle")
                                            .accessibilityHidden(true)
                                    }
                                    .frame(minHeight: 32)
                                    .contentShape(Rectangle())
                                }
                                .accessibilityAddTraits(session.selection == option ? .isSelected : [])
                                .onAppear {
                                    if option == entry.options.first {
                                        do { try session.present(entry) } catch { failed = true }
                                    }
                                }
                            }
                        }
                        Button("提交答案") {
                            guard let selection = session.selection else { return }
                            do { try session.submit(selection, for: entry) } catch { failed = true }
                        }
                        .disabled(session.selection == nil)
                    }
                }
                .id(entry.id)
            } else if session.allPaused {
                ContentUnavailableView("所有題目已暫停", systemImage: "pause.circle",
                                       description: Text("請到「字典」加入其他單字。"))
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
