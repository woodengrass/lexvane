import SwiftUI

enum PracticeMode: Hashable, Codable {
    case today, extra(Date)

    func questionNumber(in session: StudySession) -> Int {
        switch self {
        case .today: session.regularCompleted + 1
        case .extra: session.todayExtraCompleted + 1
        }
    }
}

private extension StudySession {
    var regularCompleted: Int { todayCompleted - todayExtraCompleted }
}

struct PracticeView: View {
    let session: StudySession
    @Environment(\.scenePhase) private var phase
    @Binding var path: [PracticeMode]
    @Binding var showingAdditions: Bool
    @State private var failed = false
    @State private var pendingEdits: [StudySession.BudgetEdit] = []
    @State private var showingDailyTime = false
    @State private var dailyTimeHeight: CGFloat = 0
    @ScaledMetric(relativeTo: .largeTitle) private var ringSize = 264.0

    private var minutes: (normal: Int, today: Int?) {
        var value = (normal: session.normalMinutes, today: session.todayMinutes)
        for edit in pendingEdits {
            switch edit {
            case .normal(let minutes): value.normal = minutes
            case .today(let minutes): value.today = minutes
            }
        }
        return value
    }

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { space in
                let gap: CGFloat = 24
                let verticalPadding = min(24, space.size.height * 0.045)
                let availableForRing = space.size.height - dailyTimeHeight - gap - 2 * verticalPadding
                let diameter = min(ringSize, space.size.width - 64, space.size.height * 0.55, max(120, availableForRing))
                ScrollView {
                    VStack(spacing: 0) {
                        let notices = session.correctionNotices
                        if !notices.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("詞庫更正").font(.headline)
                                ForEach(notices.indices, id: \.self) { index in
                                    Text(verbatim: notices[index])
                                }
                                Text("受影響的作答不計分，也不算答錯。")
                                    .foregroundStyle(.secondary)
                            }
                            .font(.footnote)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, gap)
                        }
                        Spacer(minLength: 0)
                        Group {
                            if session.enrolledWords.isEmpty {
                                Image(systemName: "rectangle.stack")
                                    .font(.system(size: 72, weight: .light))
                                    .foregroundStyle(.secondary.opacity(0.24))
                                    .accessibilityLabel("還沒有學習單字")
                            } else {
                                progress
                            }
                        }
                        .frame(width: max(0, diameter), height: max(0, diameter))
                        dailyTime
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dailyTimeHeight = $0 }
                            .padding(.top, gap)
                        if path.isEmpty, !session.enrolledWords.isEmpty, session.recentUsage.remind,
                           let seconds = session.recentUsage.seconds {
                            let day = session.plan.day(containing: session.now())
                            HStack {
                                Button("近期平均每天 \(Int((seconds / 60).rounded())) 分鐘，調整時間？") {
                                    showingDailyTime = true
                                }
                                Button("稍後提醒", systemImage: "xmark") {
                                    do { try session.record(.insight(.deferred(day))) } catch { failed = true }
                                }
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                            }
                            .font(.subheadline)
                            .onAppear {
                                guard session.insights.reminded != day else { return }
                                do { try session.record(.insight(.reminded(day))) } catch { failed = true }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, verticalPadding)
                    .frame(minHeight: space.size.height)
                    .frame(maxWidth: .infinity)
                }
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !session.enrolledWords.isEmpty {
                    Group {
                        if !finished { startButton }
                        else if session.canStartExtraPractice { extraButton }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                    .background(Color(.systemGroupedBackground))
                }
            }
            .onChange(of: phase) {
                guard phase == .active, path.isEmpty else { return }
                do { try session.prepareToday() } catch { failed = true }
            }
            .navigationTitle("學習")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("加入紀錄", systemImage: "list.bullet") { showingAdditions = true }
                }
                ToolbarItem(placement: .topBarTrailing) { BatchAddButton(session: session) }
            }
            .navigationDestination(for: PracticeMode.self) { mode in
                QuizView(session: session, mode: mode)
            }
            .sheet(isPresented: $showingDailyTime) {
                DailyTimeSheet(normal: minutes.normal, today: minutes.today, save: saveDailyTime)
            }
            .sheet(isPresented: $showingAdditions) {
                AdditionHistoryView(session: session)
            }
            .modifier(SaveFailure(showing: $failed))
        }
    }

    private var dailyTime: some View {
        let today = minutes.today ?? minutes.normal
        let usual = minutes.normal
        let todayLabel = Text("\(today) 分鐘").font(.title3.weight(.semibold).monospacedDigit())
        let usualLabel = HStack(spacing: 4) {
            Image(systemName: "repeat")
            Text("\(usual)")
        }
        .font(.footnote.monospacedDigit())
        .foregroundStyle(.secondary)
        return Button {
            showingDailyTime = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "clock")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                if today == usual {
                    todayLabel
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline) {
                            todayLabel
                            usualLabel
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 4) {
                            todayLabel
                            usualLabel
                        }
                    }
                }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .frame(minHeight: 56)
            .background(.thinMaterial, in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(today == usual ? "今天 \(today) 分鐘" : "今天 \(today) 分鐘、每天 \(usual) 分鐘")
    }

    private func saveDailyTime(normal: Int, editedToday: Int?) {
        let normalEdits: [StudySession.BudgetEdit] = normal == minutes.normal ? [] : [.normal(normal)]
        guard let editedToday else {
            enqueue(normalEdits)
            return
        }
        // Apply the override before changing the default, or clear it after the new default is set.
        if editedToday == normal {
            enqueue(normalEdits + [.today(nil)])
        } else {
            enqueue([.today(editedToday)] + normalEdits)
        }
    }

    private func enqueue(_ edits: [StudySession.BudgetEdit]) {
        guard !edits.isEmpty else { return }
        let wasIdle = pendingEdits.isEmpty
        pendingEdits.append(contentsOf: edits)
        guard wasIdle else { return }
        Task {
            do {
                while let edit = pendingEdits.first {
                    try await session.updateBudget(edit)
                    pendingEdits.removeFirst()
                }
            } catch {
                pendingEdits.removeAll()
                failed = true
            }
        }
    }

    private var progress: some View {
        let target = session.todayTarget
        let completed = session.regularCompleted
        let fraction = finished ? 1 : Double(min(completed, target)) / Double(max(1, target))
        return ZStack {
            Circle().strokeBorder(Color.accentColor.opacity(0.17), lineWidth: 18)
            Circle()
                .inset(by: 9)
                .trim(from: 0, to: fraction)
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 18, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if finished {
                Image(systemName: "checkmark")
                    .font(.largeTitle.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            } else {
                Text("\(completed)/\(target)")
                    .font(.largeTitle.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(.horizontal, 34)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(finished ? "已完成今天的安排" : "今日學習進度")
        .accessibilityValue("已完成 \(completed) 題，共 \(target) 題")
    }

    private var startButton: some View {
        Button {
            do {
                let extraDay = pendingExtraDay
                try session.prepareNext(extraPractice: extraDay == studyDay)
                guard !finished else { return }
                path = [extraDay.map(PracticeMode.extra) ?? .today]
            } catch { failed = true }
        } label: {
            Label(action, systemImage: "play.fill")
                .frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!pendingEdits.isEmpty)
    }

    private var studyDay: Date { session.plan.day(containing: session.now()) }

    private var extraButton: some View {
        Button {
            do {
                if try session.startExtraPractice() { path = [.extra(studyDay)] }
            } catch { failed = true }
        } label: {
            Label("再練一下", systemImage: "plus.circle")
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(!pendingEdits.isEmpty)
    }

    private var pendingExtraDay: Date? {
        guard let shown = session.presentation, shown.extra == true else { return nil }
        return shown.day.map(session.plan.localStart) ?? session.plan.day(containing: shown.date)
    }

    private var finished: Bool {
        session.presentation == nil && session.todayFinished
    }

    private var action: String {
        if pendingExtraDay != nil { return "繼續加練" }
        return session.regularCompleted > 0 || session.presentation != nil ? "繼續" : "開始"
    }
}

private struct AdditionHistoryView: View {
    let session: StudySession
    @Environment(\.dismiss) private var dismiss
    @State private var expanded = Set<AdditionBatchID>()
    @State private var selectingBatch: AdditionBatchID?
    @State private var selectedWords = Set<String>()
    @State private var removal: Removal?
    @State private var failed = false

    private enum Removal {
        case batch(AdditionBatchID)
        case words(Set<String>)

        var title: String {
            switch self {
            case .batch: "移除整批單字？"
            case .words(let ids): "移除選取的 \(ids.count) 個單字？"
            }
        }
    }

    var body: some View {
        NavigationStack {
            let batches = session.additionBatches
            List(selection: selectingBatch == nil ? nil : $selectedWords) {
                if let batch = batches.first(where: { $0.id == selectingBatch }) {
                    Section {
                        ForEach(batch.words) { word in
                            WordLabel(entry: word).tag(word.id)
                        }
                    } header: {
                        batchSummary(batch)
                    }
                } else {
                    ForEach(batches) { batch in
                        Section {
                            header(batch)
                            if expanded.contains(batch.id) {
                                ForEach(batch.words) { word in
                                    WordLabel(entry: word)
                                        .swipeActions {
                                            Button("移除", systemImage: "minus.circle", role: .destructive) {
                                                remove(.words([word.id]))
                                            }
                                        }
                                }
                            }
                        }
                    }
                }
            }
            .environment(\.editMode, .constant(selectingBatch == nil ? .inactive : .active))
            .overlay {
                if batches.isEmpty {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 72, weight: .light))
                        .foregroundStyle(.secondary.opacity(0.24))
                        .accessibilityLabel("沒有加入紀錄")
                }
            }
            .navigationTitle("加入紀錄")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if selectingBatch != nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消", action: leaveSelection)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("移除 \(selectedWords.count) 個", systemImage: "trash", role: .destructive) {
                            removal = .words(selectedWords)
                        }
                        .labelStyle(.titleAndIcon)
                        .disabled(selectedWords.isEmpty)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                }
            }
            .alert(removal?.title ?? "", isPresented: Binding(
                get: { removal != nil }, set: { if !$0 { removal = nil } }
            ), presenting: removal) { request in
                Button("移除", role: .destructive) { remove(request) }
                Button("取消", role: .cancel) {}
            }
            .modifier(SaveFailure(showing: $failed))
        }
    }

    private func header(_ batch: AdditionBatch) -> some View {
        let isExpanded = expanded.contains(batch.id)
        return HStack(spacing: 4) {
            Button {
                withAnimation {
                    if isExpanded { expanded.remove(batch.id) }
                    else { expanded.insert(batch.id) }
                }
            } label: {
                HStack(spacing: 10) {
                    batchSummary(batch)
                    Spacer(minLength: 0)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "已展開" : "已收合")
            Menu {
                Button("選取", systemImage: "checkmark.circle") {
                    expanded.insert(batch.id)
                    selectingBatch = batch.id
                }
                Button("移除整批", systemImage: "trash", role: .destructive) { removal = .batch(batch.id) }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("這批單字的操作")
        }
    }

    private func batchSummary(_ batch: AdditionBatch) -> some View {
        let source: (name: String, icon: String)
        switch batch.id {
        case .dictionary: source = ("字典加入", "book")
        case .submission: source = ("批次加入", "rectangle.stack")
        case .legacy: source = ("先前加入", "clock")
        }
        return HStack {
            Image(systemName: source.icon)
                .foregroundStyle(.secondary)
                .accessibilityLabel(source.name)
            VStack(alignment: .leading, spacing: 2) {
                if let day = batch.id.day {
                    Text(ChineseDate.label(day, timeZone: .gmt))
                } else if let dates = batch.id.legacyCalendarDates {
                    Text(ChineseDate.label(dates.lowerBound...dates.upperBound, timeZone: .gmt))
                } else {
                    Text("日期不詳")
                }
                Text("\(batch.words.count) 個")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func leaveSelection() {
        selectingBatch = nil
        selectedWords.removeAll()
    }

    private func remove(_ request: Removal) {
        do {
            switch request {
            case .batch(let id):
                try session.removeAdditions(batch: id)
                expanded.remove(id)
            case .words(let ids):
                try session.removeAdditions(Array(ids))
                if selectingBatch != nil { leaveSelection() }
            }
        } catch {
            failed = true
        }
    }
}

private struct DailyTimeSheet: View {
    private enum Scope { case today, daily }

    let initialNormal: Int
    let initialToday: Int?
    let save: (Int, Int?) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var scope = Scope.today
    @State private var normal: Int
    @State private var editedToday: Int?

    init(normal: Int, today: Int?, save: @escaping (Int, Int?) -> Void) {
        initialNormal = normal
        initialToday = today
        self.save = save
        _normal = State(initialValue: normal)
    }

    private var todayMinutes: Int { editedToday ?? initialToday ?? normal }

    private var todaySelection: Binding<Int> {
        Binding(get: { todayMinutes }, set: { value in
            guard value != todayMinutes else { return }
            editedToday = value
        })
    }

    var body: some View {
        let selection = scope == .today ? todaySelection : $normal
        let initial = scope == .today ? initialToday ?? initialNormal : initialNormal
        NavigationStack {
            ScrollView {
                if textSize.isAccessibilitySize {
                    Text("\(selection.wrappedValue) 分鐘")
                        .font(.title2.monospacedDigit())
                        .accessibilityHidden(true)
                }
                Picker(scope == .today ? "今天的分鐘數" : "每天的分鐘數", selection: selection) {
                    ForEach(DailyPlan.selectableMinutes, id: \.self) { value in
                        Text("\(value) 分鐘").tag(value)
                    }
                    // Older backups can contain values above the picker’s range.
                    if !DailyPlan.selectableMinutes.contains(initial) {
                        Text("\(initial) 分鐘").tag(initial)
                    }
                }
                .pickerStyle(.wheel)
                .id(scope)

                Picker("時間範圍", selection: $scope) {
                    Text("今天").tag(Scope.today)
                    Text("每天").tag(Scope.daily)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
            }
            .navigationTitle("每日時間")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        save(normal, editedToday)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .accessibilityAction(.escape) { dismiss() }
        }
        .presentationDetents(textSize.isAccessibilitySize ? [.large] : [.height(360)])
        .presentationDragIndicator(.visible)
    }
}

struct BatchAddButton: View {
    let session: StudySession?
    @State private var showingBatch = false

    var body: some View {
        Button("批次加入", systemImage: "plus") { showingBatch = true }
            .labelStyle(.iconOnly)
            .disabled(session == nil)
            .sheet(isPresented: $showingBatch) {
                if let session { BatchView(session: session) }
            }
    }
}

extension StudySession {
    func correctionTapID(studying: Bool) -> UUID? {
        feedback?.correct == false && studying ? presentation?.id : nil
    }
}

private struct QuizView: View {
    let session: StudySession
    let mode: PracticeMode
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.showingShakeReport) private var showingShakeReport
    @State private var automaticAdvance: UUID?
    @State private var showingActions = false
    @State private var pauseID: UUID?
    @State private var report: Report?
    @State private var failed = false
    @State private var needsRetry = false

    private var studyDay: Date { session.plan.day(containing: session.now()) }
    private var extraDay: Date? {
        if case .extra(let day) = mode { return day }
        return nil
    }
    private var isExtra: Bool { extraDay != nil }
    private var number: Int { mode.questionNumber(in: session) }
    private var showTotal: Bool { !isExtra && number <= session.todayTarget }
    private var finished: Bool { !isExtra && session.presentation == nil && session.todayFinished }

    private var studying: Bool {
        phase == .active && report == nil && !showingShakeReport && !showingActions && pauseID == nil
    }

    private struct Report: Identifiable {
        let id = UUID()
        let target: ReportTarget
        let version: String
        var answerID: UUID?

        static func answered(_ answer: PracticeAnswer) -> Report {
            Report(target: .question(answer.exercise), version: answer.version, answerID: answer.presentationID)
        }
    }

    private var previous: PracticeAnswer? {
        session.answers.dropLast(session.feedback == nil ? 0 : 1).last
    }

    var body: some View {
        let wrongID = session.correctionTapID(studying: studying)
        VStack(spacing: 0) {
            if let shown = session.presentation {
                if showTotal {
                    ProgressView(value: Double(number), total: Double(session.todayTarget))
                        .padding(.horizontal)
                        .accessibilityHidden(true)
                }
                ExerciseView(exercise: shown.exercise, revealed: session.revealed, feedback: session.feedback,
                             cardDetail: session.cardDetail,
                             choiceUnavailable: ExerciseView.choiceUnavailable(for: shown.exercise, in: session),
                             phase: session.phase, studying: studying,
                             select: { answer($0, for: shown.id) },
                             reveal: { manual in save { try session.reveal(manual, for: shown.id) } },
                             cardPhase: { phase in save { try session.cardPhase(phase, for: shown.id) } },
                             rate: { familiar in
                                 save {
                                     try session.rate(familiar, for: shown.id, extraPractice: isExtra)
                                     try prepareQuestion()
                                 }
                             },
                             advance: { advance(shown.id) },
                             delay: .seconds(max(0, Double(shown.delaySeconds) - session.waitedSeconds)))
                .id(shown.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if session.feedback?.correct == true && automaticAdvance == nil {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let last = isExtra ? extraDay != studyDay : (number >= session.todayTarget || session.todayFinished)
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
                    Text("今日已完成 \(session.regularCompleted) 題。單字卡不計分。")
                } actions: {
                    Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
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
                    let title = isExtra ? "加練 · 第 \(number) 題" : "今日第 \(number) 題"
                    Text(prefix + (showTotal ? "\(number) / \(session.todayTarget)" : title))
                        .font(.headline.monospacedDigit())
                        .accessibilityLabel(prefix + (showTotal ? "今日第 \(number) 題，共 \(session.todayTarget) 題"
                                                                : title))
                }
            }
            if session.presentation != nil || previous != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    flag
                }
            }
        }
        .sheet(item: $report) { item in
            ReportView(target: item.target, version: item.version,
                       localAnswer: item.answerID.map { (session, $0) })
        }
        .alert("暫停這組題目？", isPresented: Binding(get: { pauseID != nil }, set: { if !$0 { pauseID = nil } }),
               presenting: pauseID) { id in
            Button("確認暫停", role: .destructive) { save { try session.pause(id) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text(ReportView.pauseExplanation)
        }
        .onAppear {
            if studying, session.feedback?.correct == true, !voiceOver {
                automaticAdvance = session.presentation?.id
            }
        }
        .onChange(of: studying, initial: true) {
            save {
                if studying {
                    try prepareQuestion()
                } else {
                    automaticAdvance = nil
                    try session.stopActivity()
                }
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
        return ReportFlag(title: answered ? "回報錯誤或暫停這組題目" : "回報錯誤") {
            automaticAdvance = nil
            if let shown {
                if answered || last != nil { showingActions = true }
                else { reportCurrent(shown) }
            } else if let last {
                report = .answered(last)
            }
        }
        .confirmationDialog("回報與暫停", isPresented: $showingActions) {
            if let shown {
                Button(shown.exercise.mode == .card ? "回報這張單字卡" : "回報這一題") { reportCurrent(shown) }
                if let last {
                    Button("回報上一道已答選擇題") {
                        report = .answered(last)
                    }
                }
                if answered {
                    let paused = session.excludedAnswers.contains(shown.id)
                    Button(paused ? "這組題目已暫停" : "暫停這組題目") { pauseID = shown.id }
                        .disabled(paused)
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func reportCurrent(_ shown: Presentation) {
        let target: ReportTarget
        if let answer = session.feedback, answer.presentationID == shown.id {
            report = .answered(answer)
            return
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
        if let extraDay, extraDay != studyDay {
            try session.prepareToday()
            if session.presentation == nil {
                try session.stopActivity()
                dismiss()
                return
            }
        } else {
            try session.prepareNext(extraPractice: isExtra)
        }
        guard studying, !finished else {
            try session.stopActivity()
            return
        }
        guard let entry = session.current else {
            try session.stopActivity()
            if isExtra { dismiss() }
            else { needsRetry = true }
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
