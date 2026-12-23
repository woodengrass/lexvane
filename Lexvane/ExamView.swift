import SwiftUI
import UniformTypeIdentifiers

enum ExamRoute: Codable, Hashable {
    case detail(UUID)
    case progress(UUID)
    case items(UUID, ScopeList)

    enum ScopeList: String, Codable {
        case all, missing, unseen, atRisk, english, chinese

        var title: String {
            switch self {
            case .all: "完整範圍"
            case .missing: "未收錄"
            case .unseen: "還沒學過"
            case .atRisk: "待加強"
            case .english, .chinese: "還需複習"
            }
        }

        func items(in exam: StudyExam, progress: ExamProgress) -> [ExamItem] {
            switch self {
            case .all: exam.items
            case .missing: progress.missing
            case .unseen: progress.unseen
            case .atRisk: progress.atRisk
            case .english: progress.english.unchecked
            case .chinese: progress.chinese.unchecked
            }
        }
    }

    var examID: UUID {
        switch self {
        case .detail(let id), .progress(let id), .items(let id, _): id
        }
    }
}

struct ExamListView: View {
    let session: StudySession
    @Binding var path: [ExamRoute]
    @State private var creating = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                let now = session.now()
                rows("準備中", session.exams.filter { $0.isActive(at: now) }, at: now)
                rows("已結束", session.exams.filter { !$0.isActive(at: now) }.reversed(), at: now)
            }
            .overlay {
                if session.exams.isEmpty {
                    ContentUnavailableView("尚未加入考試", systemImage: "calendar")
                }
            }
            .navigationTitle("考試")
            .toolbar {
                Button("新增考試", systemImage: "plus") { creating = true }
            }
            .sheet(isPresented: $creating) { ExamEditor(session: session, original: nil) }
            .navigationDestination(for: ExamRoute.self) { route in
                ExamDetail(session: session, route: route)
            }
        }
    }

    @ViewBuilder private func rows(_ title: String, _ exams: [StudyExam], at now: Date) -> some View {
        if !exams.isEmpty {
            Section(title) {
                ForEach(exams) { exam in
                    let progress = exam.progress(memory: session.memory, at: now, availableIDs: session.enrolled)
                    NavigationLink(value: ExamRoute.detail(exam.id)) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                if exam.important == true {
                                    Image(systemName: "star.fill").foregroundStyle(.orange)
                                        .accessibilityLabel("重要考試")
                                }
                                Text(exam.name).font(.headline)
                            }
                            Text(exam.dateLabel)
                                .font(.subheadline).foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                ProgressView(value: progress.averageRecall ?? 0)
                                Text(memoryRateLabel(progress.averageRecall))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("平均記憶率")
                            .accessibilityValue(memoryRateLabel(progress.averageRecall))
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
    }
}

private extension StudyExam {
    var dateLabel: String {
        ChineseDate.label(deadline, timeZone: timeZone)
    }

    func daysRemaining(at now: Date) -> Int {
        let calendar = Self.calendar(in: timeZone)
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: deadline).day ?? 0
    }
}

private func memoryRateLabel(_ rate: Double?) -> String {
    rate?.formatted(.percent.precision(.fractionLength(0))) ?? "—"
}

private struct ExamProgressRing: View {
    let rate: Double?

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().strokeBorder(.tint.opacity(0.16), lineWidth: 12)
                if let rate, rate > 0 {
                    Circle().inset(by: 6)
                        .trim(from: 0, to: rate)
                        .stroke(.tint, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: 148, height: 148)
            .overlay {
                Text(memoryRateLabel(rate))
                    .font(.title.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.45)
                    .padding(.horizontal, 18)
            }
            Text("平均記憶率")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("平均記憶率")
        .accessibilityValue(memoryRateLabel(rate))
    }
}

private struct ExamEditor: View {
    let session: StudySession
    let original: StudyExam?
    private let scope: ExamScope
    private let zone: TimeZone
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .body) private var scopeEditorHeight = 84.0
    @State private var name: String
    @State private var important: Bool
    @State private var date: Date
    @State private var rescheduling = false
    @State private var invalidDate = false
    @State private var kept: [ExamItem]
    @State private var text = ""
    @State private var selections: [String: Set<String>] = [:]
    @State private var importing = false
    @State private var importFailed = false
    @State private var failed = false
    @FocusState private var editingScope: Bool

    init(session: StudySession, original: StudyExam?) {
        self.session = session
        self.original = original
        scope = ExamScope(catalog: session.catalog)
        let zone = TimeZone.current
        self.zone = zone
        _name = State(initialValue: original?.name ?? "")
        _important = State(initialValue: original?.important == true)
        let calendar = StudyExam.calendar(in: zone)
        let today = calendar.startOfDay(for: session.now())
        _date = State(initialValue: calendar.date(byAdding: .day, value: 7, to: today)!)
        _kept = State(initialValue: original?.items ?? [])
    }

    private var savedSchedule: StudyExam? { rescheduling ? nil : original }
    private var calendar: Calendar { StudyExam.calendar(in: zone) }

    private func draft(items: [ExamItem]) -> StudyExam {
        StudyExam(id: original?.id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                  deadline: savedSchedule?.deadline ?? calendar.startOfDay(for: date),
                  timeZoneID: savedSchedule?.timeZoneID ?? zone.identifier,
                  items: items, important: important ? true : nil)
    }

    private func selectableDates(at now: Date) -> PartialRangeFrom<Date> {
        StudyExam.selectableDates(at: now, timeZone: zone)
    }

    var body: some View {
        let now = session.now()
        let scopeDraft = scope.resolve(text, selections: selections, keeping: kept)
        let exam = draft(items: scopeDraft.items)
        NavigationStack {
            Form {
                Section {
                    TextField("考試名稱", text: $name)
                    dateField(exam, at: now)
                    Toggle("重要考試", isOn: $important)
                }
                Section {
                    TextEditor(text: $text)
                        .focused($editingScope)
                        .frame(minHeight: min(scopeEditorHeight, 160), maxHeight: 240)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("英文單字或片語，每行一項")
                        .overlay(alignment: .topLeading) {
                            if text.isEmpty {
                                Text("英文單字或片語，每行一項")
                                    .foregroundStyle(Color(uiColor: .placeholderText))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.top, 8).padding(.horizontal, 5)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                    Button("匯入文字檔", systemImage: "doc") {
                        editingScope = false
                        importing = true
                    }
                } header: {
                    Text("加入範圍")
                }
                if !scopeDraft.rows.isEmpty { scopeSection(scopeDraft) }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: text) {
                let keys = Set((Catalog.importTerms(text) + kept.map(\.term)).map(session.catalog.importKey))
                selections = selections.filter { keys.contains($0.key) }
            }
            .navigationTitle(original == nil ? "新增考試" : "編輯考試")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("儲存") {
                        guard savedSchedule != nil || selectableDates(at: session.now()).contains(exam.deadline) else {
                            invalidDate = true
                            return
                        }
                        do { try session.saveExam(exam); dismiss() } catch { failed = true }
                    }
                    .disabled(exam.name.isEmpty || exam.items.isEmpty)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    if editingScope {
                        Spacer()
                        Button("收起鍵盤", systemImage: "keyboard.chevron.compact.down") { editingScope = false }
                            .labelStyle(.iconOnly)
                    }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText]) { result in
                do {
                    let imported = try importText(from: result)
                    text += (text.isEmpty ? "" : "\n") + imported
                } catch { importFailed = true }
            }
            .alert("無法讀取檔案，請選擇 UTF-8 文字檔。", isPresented: $importFailed) { Button("好") {} }
            .alert("考試日期最早為明天", isPresented: $invalidDate) { Button("好") {} }
            .modifier(SaveFailure(showing: $failed))
        }
    }

    @ViewBuilder private func dateField(_ exam: StudyExam, at now: Date) -> some View {
        let selectable = selectableDates(at: now)
        if let savedSchedule {
            LabeledContent("考試日期", value: savedSchedule.dateLabel)
            if !savedSchedule.isActive(at: now) {
                Label("考期已過", systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button("改期", systemImage: "calendar.badge.clock") {
                let savedCalendar = StudyExam.calendar(in: savedSchedule.timeZone)
                let day = savedCalendar.dateComponents([.year, .month, .day], from: savedSchedule.deadline)
                date = max(calendar.date(from: day)!, selectable.lowerBound)
                rescheduling = true
            }
        } else if selectable.contains(exam.deadline) {
            DatePicker("考試日期", selection: $date, in: selectable, displayedComponents: .date)
                .environment(\.locale, ChineseDate.locale)
                .environment(\.calendar, calendar)
                .environment(\.timeZone, zone)
            if original != nil {
                Button("保留原考期") { rescheduling = false }
            }
        } else {
            LabeledContent("考試日期", value: exam.dateLabel)
            Button("改為 \(ChineseDate.label(selectable.lowerBound, timeZone: zone))") {
                date = selectable.lowerBound
            }
        }
    }

    private func scopeSection(_ draft: ExamScope.Draft) -> some View {
        let known = draft.items.compactMap(\.wordID).filter { scope.entries[$0] != nil }
        let enrolled = session.enrolled
        let shared = known.filter(enrolled.contains).count
        let missing = draft.items.count - known.count
        let unlistedTerms = draft.items.filter { $0.wordID == nil }.map(\.term)
        let unlisted = Set(unlistedTerms.map(session.catalog.importKey))
        return Section {
            ReportAllMissingButton(terms: unlistedTerms, version: session.catalog.version)
            ForEach(draft.rows) { row in
                ImportSenseRow(row: row, unavailable: draft.unavailable.contains(row.id),
                               missingReportVersion: unlisted.contains(row.id) ? session.catalog.version : nil) {
                    selections[row.id] = $0
                }
                .swipeActions {
                    Button("移除", systemImage: "trash", role: .destructive) {
                        selections[row.id] = nil
                        let remaining = scope.removing(row.id, from: text, keeping: kept)
                        kept = remaining.kept
                        text = remaining.text
                    }
                }
            }
        } header: {
            Text("範圍 · \(draft.items.count) 項")
        } footer: {
            Text("可學 \(known.count) · 已在學習 \(shared) · 新加入 \(known.count - shared) · 未收錄 \(missing)")
        }
    }
}

private struct ExamDetail: View {
    let session: StudySession
    let route: ExamRoute
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var removing = false
    @State private var failed = false

    var body: some View {
        if let exam = session.exams.first(where: { $0.id == route.examID }) {
            let now = session.now()
            let active = exam.isActive(at: now)
            let progress = exam.progress(memory: session.memory, at: now, availableIDs: session.enrolled)
            switch route {
            case .detail:
                detail(exam, progress, at: now, active: active)
            case .progress:
                breakdown(exam, progress, active: active)
            case .items(_, let list):
                scopeList(list, exam: exam, progress: progress)
            }
        }
    }

    private func detail(_ exam: StudyExam, _ progress: ExamProgress, at now: Date, active: Bool) -> some View {
        List {
            Section {
                VStack(spacing: 12) {
                    ExamProgressRing(rate: progress.averageRecall)
                    Text(exam.dateLabel)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                    Text(active ? "剩 \(exam.daysRemaining(at: now)) 天" : "已結束")
                        .font(.subheadline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .multilineTextAlignment(.center)
            }
            Section {
                if active && !progress.atRisk.isEmpty {
                    itemLink(.atRisk, exam: exam, progress: progress, icon: "exclamationmark.circle")
                }
                if active && progress.available > 0 {
                    ForecastRow(session: session, exam: exam)
                        .id(ForecastKey(session: session))
                }
                NavigationLink(value: ExamRoute.progress(exam.id)) {
                    Label("範圍與進度", systemImage: "list.bullet")
                }
            }
            Section {
                Button("刪除考試", role: .destructive) { removing = true }
            }
        }
        .navigationTitle(exam.name)
        .toolbar { Button("編輯") { editing = true } }
        .sheet(isPresented: $editing) { ExamEditor(session: session, original: exam) }
        .confirmationDialog("刪除考試？", isPresented: $removing) {
            Button("刪除考試", role: .destructive) {
                do { try session.removeExam(exam.id); dismiss() } catch { failed = true }
            }
        } message: { Text("只屬於這場考試的單字將停止出題，學習紀錄會保留。") }
        .modifier(SaveFailure(showing: $failed))
    }

    private func breakdown(_ exam: StudyExam, _ progress: ExamProgress, active: Bool) -> some View {
        let newlyListed = exam.items.filter { item in
            item.connectedByUpdate == true && item.wordID.map(session.enrolled.contains) == true
        }
        return List {
            Section("範圍") {
                itemLink(.all, exam: exam, progress: progress)
                LabeledContent("可學", value: "\(progress.available) / \(progress.total)")
                itemLink(.missing, exam: exam, progress: progress)
                itemLink(.unseen, exam: exam, progress: progress)
                if !active { itemLink(.atRisk, exam: exam, progress: progress) }
            }
            if !newlyListed.isEmpty {
                Section("詞庫新收錄") {
                    ForEach(newlyListed, id: \.self) { item in
                        Label(item.term, systemImage: "checkmark.circle")
                    }
                }
            }
            direction("看英文選中文", progress.english, list: .english, exam: exam, progress: progress)
            direction("看中文選英文", progress.chinese, list: .chinese, exam: exam, progress: progress)
        }
        .navigationTitle("範圍與進度")
    }

    @ViewBuilder private func itemLink(_ list: ExamRoute.ScopeList, exam: StudyExam,
                                       progress: ExamProgress, icon: String? = nil) -> some View {
        let count = list.items(in: exam, progress: progress).count
        if count == 0 {
            LabeledContent(list.title, value: "0")
        } else {
            NavigationLink(value: ExamRoute.items(exam.id, list)) {
                if let icon {
                    Label(list.title, systemImage: icon)
                } else {
                    LabeledContent(list.title, value: "\(count)")
                }
            }
        }
    }

    private func scopeList(_ list: ExamRoute.ScopeList, exam: StudyExam, progress: ExamProgress) -> some View {
        let items = list.items(in: exam, progress: progress)
        return List {
            if list == .missing {
                ReportAllMissingButton(terms: items.filter { $0.wordID == nil }.map(\.term), version: session.catalog.version)
            }
            ForEach(items, id: \.self) { item in
                if let id = item.wordID, let word = session.catalog.dictionary[id]?.senses.first(where: { $0.id == id })?.study {
                    WordLabel(entry: word)
                } else if list == .missing, item.wordID == nil {
                    UnlistedTermRow(term: item.term, reportVersion: session.catalog.version)
                } else {
                    LabeledContent(item.term, value: "未收錄")
                }
            }
        }
        .navigationTitle(list.title)
    }

    private func direction(_ title: String, _ direction: ExamProgress.Direction, list: ExamRoute.ScopeList,
                           exam: StudyExam, progress: ExamProgress) -> some View {
        Section(title) {
            let total = progress.available
            LabeledContent("平均記憶率", value: memoryRateLabel(total > 0 ? direction.recallTotal / Double(total) : nil))
            itemLink(list, exam: exam, progress: progress)
        }
    }
}

private struct ForecastRow: View {
    let session: StudySession
    let exam: StudyExam
    @State private var scenario: ExamForecast.Scenario?
    @State private var running = true

    var body: some View {
        if running {
            ProgressView("預估中")
                .task(id: exam) {
                    let result = try? await ExamForecast(session: session, exam: exam).run()
                    guard !Task.isCancelled else { return }
                    scenario = result
                    running = false
                }
        } else if let scenario, !scenario.truncated, let rate = scenario.progress.averageRecall {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text("考試當天約 \(memoryRateLabel(rate))").font(.headline)
                    Text("每天學 \(session.normalMinutes) 分鐘").font(.subheadline).foregroundStyle(.secondary)
                    let progress = scenario.progress
                    Text("預估涵蓋 \(progress.reached) / \(progress.total)（\(memoryRateLabel(Double(progress.reached) / Double(max(1, progress.total))))）")
                        .font(.subheadline)
                    Text("預估記得約 \(Int((rate * Double(progress.available)).rounded())) 個")
                        .font(.subheadline)
                    if scenario.gapCount > 0 {
                        Text("待補強 \(scenario.gapCount) 個 · 再練一遍約 \(max(1, Int(ceil(scenario.gapSeconds / 60)))) 分鐘")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if !progress.missing.isEmpty {
                        Text("未收錄 \(progress.missing.count) 個").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: "chart.line.uptrend.xyaxis")
            }
        }
    }
}
