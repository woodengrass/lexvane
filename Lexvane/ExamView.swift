import SwiftUI
import UniformTypeIdentifiers

struct ExamListView: View {
    let session: StudySession
    @State private var creating = false

    var body: some View {
        NavigationStack {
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
        }
    }

    @ViewBuilder private func rows(_ title: String, _ exams: [StudyExam], at now: Date) -> some View {
        if !exams.isEmpty {
            Section(title) {
                ForEach(exams) { exam in
                    let progress = exam.progress(memory: session.memory, at: now, availableIDs: session.enrolled)
                    NavigationLink {
                        ExamDetail(session: session, id: exam.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(exam.name).font(.headline)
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
    @State private var date: Date
    @State private var rescheduling = false
    @State private var invalidDate = false
    @State private var kept: [ExamItem]
    @State private var newDictionaryIDs = Set<String>()
    @State private var text = ""
    @State private var selections: [String: String] = [:]
    @State private var query = ""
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
        let calendar = StudyExam.calendar(in: zone)
        let today = calendar.startOfDay(for: session.now())
        _date = State(initialValue: calendar.date(byAdding: .day, value: 7, to: today)!)
        _kept = State(initialValue: original?.items ?? [])
    }

    private var savedSchedule: StudyExam? { rescheduling ? nil : original }
    private var calendar: Calendar { StudyExam.calendar(in: zone) }

    private var draft: StudyExam {
        StudyExam(id: original?.id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                  deadline: savedSchedule?.deadline ?? calendar.startOfDay(for: date),
                  timeZoneID: savedSchedule?.timeZoneID ?? zone.identifier,
                  items: scope.resolve(text, selections: selections, keeping: kept,
                                        newDictionaryIDs: newDictionaryIDs))
    }

    private func selectableDates(at now: Date) -> PartialRangeFrom<Date> {
        StudyExam.selectableDates(at: now, timeZone: zone)
    }

    var body: some View {
        let now = session.now()
        let exam = draft
        let ambiguous = scope.terms(text).filter { (scope.candidates[Catalog.key($0)]?.count ?? 0) > 1 }
        NavigationStack {
            Form {
                Section {
                    TextField("考試名稱", text: $name)
                    dateField(exam, at: now)
                }
                Section {
                    NavigationLink("從字典選取") { search }
                    TextEditor(text: $text)
                        .focused($editingScope)
                        .frame(minHeight: scopeEditorHeight)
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
                    Button("匯入文字檔") {
                        editingScope = false
                        importing = true
                    }
                } header: {
                    Text("加入範圍")
                }
                if !ambiguous.isEmpty {
                    Section("義項") {
                        ForEach(ambiguous, id: \.self) { term in sensePicker(term) }
                    }
                }
                if !exam.items.isEmpty { scopeSection(exam.items) }
            }
            .scrollDismissesKeyboard(.interactively)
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
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    text += "\n" + (try String(contentsOf: url, encoding: .utf8))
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

    private var search: some View {
        let selected = Set(kept.compactMap(\.wordID))
        return List(session.catalog.search(query)) { word in
            Button {
                if selected.contains(word.id) {
                    kept.removeAll { $0.wordID == word.id }
                } else {
                    newDictionaryIDs.insert(word.id)
                    kept.append(ExamItem(term: word.word, wordID: word.id))
                }
            } label: {
                HStack {
                    WordLabel(entry: word).foregroundStyle(.primary)
                    Spacer()
                    if selected.contains(word.id) { Image(systemName: "checkmark").accessibilityLabel("已選取") }
                }
            }
        }
        .navigationTitle(name.isEmpty ? "選取考試範圍" : name)
        .searchable(text: $query, prompt: "搜尋英文單字或詞形")
        .textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    @ViewBuilder private func itemRow(_ item: ExamItem) -> some View {
        if let id = item.wordID, let entry = scope.entries[id] {
            WordLabel(entry: entry)
        } else {
            LabeledContent(item.term, value: "未收錄")
        }
    }

    @ViewBuilder private func sensePicker(_ term: String) -> some View {
        let key = Catalog.key(term)
        if let choices = scope.candidates[key], let first = choices.first {
            Picker(term, selection: Binding(get: { selections[key] ?? first.id },
                                            set: { selections[key] = $0 })) {
                ForEach(choices) { word in
                    Text("\(word.word) · \(word.partOfSpeech) · \(word.meaning)").tag(word.id)
                }
            }
        }
    }

    private func scopeSection(_ items: [ExamItem]) -> some View {
        let known = items.compactMap(\.wordID).filter { scope.entries[$0] != nil }
        let enrolled = session.enrolled
        let shared = known.filter(enrolled.contains).count
        return Section {
            ForEach(items, id: \.self) { item in
                itemRow(item)
                    .swipeActions {
                        Button("移除", systemImage: "trash", role: .destructive) {
                            let remaining = scope.removing(item, from: text, selections: selections,
                                                           keeping: kept, newDictionaryIDs: newDictionaryIDs)
                            kept = remaining.kept
                            text = remaining.text
                        }
                    }
            }
        } header: {
            Text("範圍 · \(items.count) 項")
        } footer: {
            Text("可學 \(known.count) · 已在學習 \(shared) · 新加入 \(known.count - shared) · 未收錄 \(items.count - known.count)")
        }
    }
}

private struct ExamDetail: View {
    let session: StudySession
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var removing = false
    @State private var failed = false

    var body: some View {
        if let exam = session.exams.first(where: { $0.id == id }) {
            let now = session.now()
            let active = exam.isActive(at: now)
            let progress = exam.progress(memory: session.memory, at: now, availableIDs: session.enrolled)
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
                        itemLink("待加強", progress.atRisk, icon: "exclamationmark.circle")
                    }
                    if active && progress.available > 0 {
                        ForecastRow(session: session, exam: exam)
                            .id(ForecastKey(exams: session.exams, step: session.step, minutes: session.dailyMinutes,
                                            normal: session.normalMinutes, completed: session.todayCompleted))
                    }
                    NavigationLink {
                        breakdown(exam, progress, active: active)
                    } label: {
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
                    do { try session.removeExam(id); dismiss() } catch { failed = true }
                }
            } message: { Text("會移除這場考試與範圍，已加入的詞與學習紀錄仍會保留。") }
            .modifier(SaveFailure(showing: $failed))
        }
    }

    private func breakdown(_ exam: StudyExam, _ progress: ExamProgress, active: Bool) -> some View {
        List {
            Section("範圍") {
                itemLink("完整範圍", exam.items)
                LabeledContent("可學", value: "\(progress.available) / \(progress.total)")
                itemLink("未收錄", progress.missing)
                itemLink("還沒學過", progress.unseen)
                if !active { itemLink("待加強", progress.atRisk) }
            }
            direction("看英文選中文", progress.english, total: progress.available)
            direction("看中文選英文", progress.chinese, total: progress.available)
        }
        .navigationTitle("範圍與進度")
    }

    @ViewBuilder private func itemLink(_ title: String, _ list: [ExamItem], icon: String? = nil) -> some View {
        if list.isEmpty {
            LabeledContent(title, value: "0")
        } else {
            NavigationLink {
                let entries = Dictionary(uniqueKeysWithValues: session.catalog.words.map { ($0.id, $0) })
                List(list, id: \.self) { item in
                    if let id = item.wordID, session.enrolled.contains(id), let word = entries[id] { WordLabel(entry: word) }
                    else { LabeledContent(item.term, value: "未收錄") }
                }.navigationTitle(title)
            } label: {
                if let icon {
                    Label(title, systemImage: icon)
                } else {
                    LabeledContent(title, value: "\(list.count)")
                }
            }
        }
    }

    private func direction(_ title: String, _ direction: ExamProgress.Direction, total: Int) -> some View {
        Section(title) {
            LabeledContent("平均記憶率", value: memoryRateLabel(total > 0 ? direction.recallTotal / Double(total) : nil))
            itemLink("還需複習", direction.unchecked)
        }
    }
}

private struct ForecastKey: Hashable {
    let exams: [StudyExam]
    let step: Int
    let minutes: Int
    let normal: Int
    let completed: Int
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
                }
            } icon: {
                Image(systemName: "chart.line.uptrend.xyaxis")
            }
        }
    }
}
