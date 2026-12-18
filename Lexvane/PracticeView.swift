import SwiftUI

enum PracticeMode: Hashable { case today, extra }

struct PracticeView: View {
    let session: StudySession
    @Environment(\.scenePhase) private var phase
    @Binding var path: [PracticeMode]
    @State private var failed = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    Stepper("每天 \(session.dailyMinutes) 分鐘", value: Binding(
                        get: { session.dailyMinutes },
                        set: { minutes in
                            do { try session.setDailyMinutes(minutes) } catch { failed = true }
                        }
                    ), in: 1...60)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("今日預計 \(session.todayTarget) 題，已完成 \(session.todayCompleted) 題")
                            .font(.subheadline.monospacedDigit())
                        ProgressView(value: Double(min(session.todayCompleted, session.todayTarget)),
                                     total: Double(session.todayTarget))
                            .accessibilityHidden(true)
                        if finished { Label("已完成今天的安排", systemImage: "checkmark.circle") }
                    }
                }
                if session.enrolledWords.isEmpty {
                    ContentUnavailableView("還沒有學習單字",
                                           systemImage: "rectangle.stack",
                                           description: Text("到「字典」開啟詞條，點「加入學習」，或使用批次加入。"))
                        .listRowBackground(Color.clear)
                } else {
                    Section {
                        Button {
                            do {
                                let optedIn = finished
                                try session.prepareNext(extraPractice: optedIn)
                                guard !finished || optedIn else { return }
                                path = [finished ? .extra : .today]
                            } catch { failed = true }
                        } label: {
                            Label(action, systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                    Section("已加入") {
                        ForEach(session.enrolledWords) { WordLabel(entry: $0) }
                    }
                }
            }
            .onChange(of: phase) {
                guard phase == .active, path.isEmpty else { return }
                do { try session.prepareToday() } catch { failed = true }
            }
            .navigationTitle("學習")
            .navigationDestination(for: PracticeMode.self) { mode in
                QuizView(session: session, mode: mode)
            }
            .modifier(SaveFailure(showing: $failed))
        }
    }

    private var finished: Bool {
        session.presentation == nil && session.todayFinished
    }

    private var action: String {
        if finished { return "繼續加練" }
        return session.todayCompleted > 0 || session.presentation != nil ? "繼續今日學習" : "開始今日學習"
    }
}

private struct QuizView: View {
    let session: StudySession
    let mode: PracticeMode
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var automaticAdvance: UUID?
    @State private var showingActions = false
    @State private var pauseID: UUID?
    @State private var report: Report?
    @State private var failed = false
    @State private var extraPractice = false
    @State private var needsRetry = false

    private var isExtra: Bool { mode == .extra || extraPractice }
    private var number: Int { session.todayCompleted + 1 }
    private var showTotal: Bool { !isExtra && number <= session.todayTarget }
    private var finished: Bool { !isExtra && session.presentation == nil && session.todayFinished }

    private var studying: Bool {
        phase == .active && report == nil && !showingActions && pauseID == nil
    }

    private struct Report: Identifiable {
        let id = UUID()
        let target: ReportTarget
        let version: String
    }

    private var previous: PracticeAnswer? {
        session.answers.dropLast(session.feedback == nil ? 0 : 1).last
    }

    var body: some View {
        let wrongID = session.feedback?.correct == false && studying ? session.presentation?.id : nil
        VStack(spacing: 0) {
            if let shown = session.presentation {
                if showTotal {
                    ProgressView(value: Double(number), total: Double(session.todayTarget))
                        .padding(.horizontal)
                        .accessibilityHidden(true)
                }
                ExerciseView(exercise: shown.exercise, revealed: session.revealed, feedback: session.feedback,
                             cardDetail: session.cardDetail,
                             select: { answer($0, for: shown.id) },
                             reveal: { manual in save { try session.reveal(manual, for: shown.id) } },
                             rate: { familiar in
                                 save {
                                     try session.rate(familiar, for: shown.id, extraPractice: isExtra)
                                     try prepareQuestion()
                                 }
                             },
                             advance: { advance(shown.id) },
                             delay: .seconds(shown.delaySeconds))
                .id(shown.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if session.feedback?.correct == true && automaticAdvance == nil {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let last = !isExtra && (number >= session.todayTarget || session.todayFinished)
                        Button(last ? "完成練習" : "下一題") { advance(shown.id) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.bottom)
                }
            } else if finished {
                ContentUnavailableView {
                    Label("已完成今天的安排", systemImage: "checkmark.circle")
                } description: {
                    Text("今日已完成 \(session.todayCompleted) 題。單字卡不計分。")
                } actions: {
                    Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    Button("繼續加練") {
                        save {
                            extraPractice = true
                            try prepareQuestion()
                        }
                    }
                }
            } else if needsRetry {
                Button("再試一次") { save { try prepareQuestion() } }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            if let wrongID { advance(wrongID) }
        }, isEnabled: wrongID != nil)
        .toolbar(.hidden, for: .tabBar)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if session.presentation != nil {
                ToolbarItem(placement: .principal) {
                    let prefix = session.isRetry ? "再練一次 · " : ""
                    Text(prefix + (showTotal ? "\(number) / \(session.todayTarget)" : "加練 · 第 \(number) 題"))
                        .font(.headline.monospacedDigit())
                        .accessibilityLabel(prefix + (showTotal ? "今日第 \(number) 題，共 \(session.todayTarget) 題"
                                                                : "加練，今日第 \(number) 題"))
                }
            }
            if session.presentation != nil || previous != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    flag
                }
            }
        }
        .sheet(item: $report) { item in
            ReportView(target: item.target, version: item.version)
        }
        .alert("暫停這組題目？", isPresented: Binding(get: { pauseID != nil }, set: { if !$0 { pauseID = nil } }),
               presenting: pauseID) { id in
            Button("確認暫停", role: .destructive) { save { try session.pause(id) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("只在這台裝置生效。保留這次作答，不算已掌握。再遇到相同方向和選項時，會改用不計分的單字卡。")
        }
        .onChange(of: studying, initial: true) {
            save {
                if studying { try prepareQuestion() }
                else { try session.stopActivity() }
            }
        }
        .onDisappear {
            automaticAdvance = nil
            save { try session.stopActivity() }
        }
        .onChange(of: phase) { automaticAdvance = nil }
        .onChange(of: voiceOver) { automaticAdvance = nil }
        .task(id: automaticAdvance) {
            guard let id = automaticAdvance else { return }
            do { try await Task.sleep(for: .milliseconds(session.correctFeedbackMilliseconds)) }
            catch { return }
            guard !Task.isCancelled, automaticAdvance == id, studying, !voiceOver,
                  session.feedback?.correct == true else { return }
            advance(id)
        }
        .modifier(SaveFailure(showing: $failed))
    }

    private var flag: some View {
        let shown = session.presentation
        let last = previous
        let answered = session.feedback != nil
        return ReportFlag(title: answered ? "回報錯誤或暫停這組題目" : "回報內容錯誤") {
            automaticAdvance = nil
            if let shown {
                if answered || last != nil { showingActions = true }
                else { reportCurrent(shown) }
            } else if let last {
                report = Report(target: .question(last.exercise), version: last.version)
            }
        }
        .confirmationDialog("回報與暫停", isPresented: $showingActions) {
            if let shown {
                Button(shown.exercise.mode == .card ? "回報這張單字卡" : "回報這一題") { reportCurrent(shown) }
                if let last {
                    Button("回報上一道已答選擇題") {
                        report = Report(target: .question(last.exercise), version: last.version)
                    }
                }
                if answered {
                    let paused = session.paused.contains(shown.exercise.questionID)
                    Button(paused ? "這組題目已暫停" : "暫停這組題目") { pauseID = shown.id }
                        .disabled(paused)
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func reportCurrent(_ shown: Presentation) {
        let target: ReportTarget
        if session.feedback != nil {
            target = .question(shown.exercise)
        } else if shown.exercise.mode == .card && session.revealed {
            target = .entry(shown.exercise.entry)
        } else {
            target = .prompt(shown.exercise)
        }
        report = Report(target: target, version: shown.version)
    }

    private func answer(_ option: String, for id: UUID) {
        guard session.presentation?.id == id, session.feedback == nil else { return }
        save {
            try session.answer(option, for: id)
            if session.feedback?.correct == true && !voiceOver && phase == .active {
                automaticAdvance = id
            }
        }
    }

    private func advance(_ id: UUID) {
        guard session.presentation?.id == id, session.feedback != nil else { return }
        automaticAdvance = nil
        save {
            try session.next(id)
            try prepareQuestion()
        }
    }

    private func prepareQuestion() throws {
        try session.prepareNext(extraPractice: isExtra)
        guard studying, !finished else {
            try session.stopActivity()
            return
        }
        guard let entry = session.current else {
            needsRetry = true
            try session.stopActivity()
            return
        }
        try session.startActivity()
        if session.presentation == nil { try session.present(entry) }
        needsRetry = false
    }

    private func save(_ action: () throws -> Void) {
        do { try action() } catch {
            needsRetry = session.presentation == nil
            failed = true
        }
    }
}
