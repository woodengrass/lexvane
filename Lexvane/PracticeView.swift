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
                            Text("範例練習 · 本輪已練習 \(session.index + (session.feedback == nil ? 0 : 1)) / \(session.queue.count) 個單字")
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
        if session.feedback != nil { return "繼續看答案" }
        return session.index == 0 && session.presentation == nil ? "開始練習" : "繼續練習"
    }
}

private struct QuizView: View {
    let session: StudySession
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingPause = false
    @State private var failed = false

    var body: some View {
        Group {
            if let shown = session.presentation {
                let entry = shown.exercise.entry
                List {
                    if let answer = session.feedback {
                        Section(shown.exercise.prompt) {
                            Label(answer.correct ? "答對了" : "答錯了",
                                  systemImage: answer.correct ? "checkmark.circle.fill" : "xmark.circle")
                                .font(.headline)
                            VStack(alignment: .leading, spacing: 10) {
                                Text("正解：\(entry.word) · \(entry.meaning)").bold()
                                if !answer.correct {
                                    Text("你選了：\(answer.option.word) · \(answer.option.meaning)")
                                }
                            }
                            .padding(.vertical, 6)
                        }
                        Button(session.allPaused ? "返回學習" : session.index + 1 == session.queue.count ? "完成練習" : "下一題") {
                            do {
                                let returnToStudy = session.allPaused
                                try session.next(shown.id)
                                if returnToStudy { dismiss() }
                            } catch { failed = true }
                        }
                        ReportButton(target: .question(answer.exercise), version: answer.version, title: "回報題目錯誤")
                        if session.paused.contains(entry.id) {
                            Label(session.allPaused ? "所有題目已暫停。請到「字典」加入其他單字。" : "這題已暫停，重練時會跳過。",
                                  systemImage: "pause.circle")
                        } else {
                            Button("暫停這題", systemImage: "pause.circle") { confirmingPause = true }
                                .confirmationDialog("暫停這題？", isPresented: $confirmingPause, titleVisibility: .visible) {
                                    Button("確認暫停", role: .destructive) {
                                        save { try session.pause(shown.id) }
                                    }
                                    Button("取消", role: .cancel) {}
                                } message: {
                                    Text("只在這台裝置生效。保留這次作答，重練時跳過這題，不算已掌握。")
                                }
                        }
                    } else {
                        ExerciseView(exercise: shown.exercise, selection: session.selection, revealed: session.revealed,
                                     select: { option in save { try session.select(option, for: shown.id) } },
                                     reveal: { manual in save { try session.reveal(manual, for: shown.id) } },
                                     submit: { save { try session.submit(shown.id) } },
                                     advance: { save { try session.next(shown.id) } },
                                     delay: .seconds(shown.delaySeconds))
                        if shown.exercise.mode == .card && session.revealed {
                            Section {
                                ReportButton(target: .entry(entry), version: shown.version, title: "回報詞條錯誤")
                            } header: {
                                Text("單字卡不計分 · 辨認未驗證")
                            }
                        }
                    }
                }
                .id(shown.id)
                .navigationTitle("第 \(session.index + 1) 個，共 \(session.queue.count) 個單字")
            } else if let entry = session.current {
                ProgressView().onAppear { save { try session.present(entry) } }
            } else if session.allPaused {
                ContentUnavailableView("所有題目已暫停", systemImage: "pause.circle",
                                       description: Text("請到「字典」加入其他單字。"))
            } else {
                ContentUnavailableView {
                    Label("本輪練習完成", systemImage: "checkmark.circle")
                } description: {
                    Text("已練習 \(session.queue.count) 個單字。單字卡不計分，辨認未驗證。")
                } actions: {
                    Button("再練一次") {
                        do { try session.restart() } catch { failed = true }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .modifier(SaveFailure(showing: $failed))
    }

    private func save(_ action: () throws -> Void) {
        do { try action() } catch { failed = true }
    }
}
