import SwiftUI
import UniformTypeIdentifiers

struct ExamListView: View {
    let session: StudySession
    @State private var creating = false

    var body: some View {
        NavigationStack {
            List {
                let now = session.now()
                rows("準備中", session.exams.filter { $0.isActive(at: now) })
                rows("已結束", session.exams.filter { !$0.isActive(at: now) }.reversed())
            }
            .overlay {
                if session.exams.isEmpty {
                    ContentUnavailableView("尚未加入考試", systemImage: "calendar",
                                           description: Text("按右上角的「＋」設定考期與範圍。所有考試與平常學習共用每日時間。"))
                }
            }
            .navigationTitle("考試")
            .toolbar {
                Button("新增考試", systemImage: "plus") { creating = true }
            }
            .sheet(isPresented: $creating) { ExamEditor(session: session, original: nil) }
        }
    }

    @ViewBuilder private func rows(_ title: String, _ exams: [StudyExam]) -> some View {
        if !exams.isEmpty {
            let available = session.enrolled
            Section(title) {
                ForEach(exams) { exam in
                    NavigationLink {
                        ExamDetail(session: session, id: exam.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(exam.name).font(.headline)
                            let missing = exam.items.filter { $0.wordID.map(available.contains) != true }.count
                            Text("\(exam.dateLabel) · 共 \(exam.items.count) 項 · 缺詞 \(missing)")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

private extension StudyExam {
    var dateLabel: String {
        deadline.formatted(Date.FormatStyle(date: .numeric, time: .omitted, timeZone: timeZone))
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
        zone = original?.timeZone ?? .current
        _name = State(initialValue: original?.name ?? "")
        _date = State(initialValue: original?.deadline ?? Calendar.current.date(byAdding: .day, value: 7, to: session.now())!)
        _kept = State(initialValue: original?.items ?? [])
    }

    private var draft: StudyExam {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return StudyExam(id: original?.id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                         deadline: calendar.startOfDay(for: date), timeZoneID: zone.identifier,
                         items: scope.resolve(text, selections: selections, keeping: kept,
                                              newDictionaryIDs: newDictionaryIDs))
    }

    var body: some View {
        let exam = draft
        let ambiguous = scope.terms(text).filter { (scope.candidates[Catalog.key($0)]?.count ?? 0) > 1 }
        NavigationStack {
            Form {
                Section {
                    TextField("考試名稱", text: $name)
                    VStack(alignment: .leading, spacing: 6) {
                        DatePicker("考試日期", selection: $date, displayedComponents: .date)
                            .environment(\.timeZone, zone)
                        if !exam.isActive(at: session.now()) {
                            Label("考期已過", systemImage: "exclamationmark.circle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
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
            .modifier(SaveFailure(showing: $failed))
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
            let progress = exam.progress(memory: session.memory, at: now, availableIDs: session.enrolled)
            List {
                Section {
                    LabeledContent("考試日期", value: exam.dateLabel)
                    items("完整範圍", exam.items)
                    LabeledContent("可學", value: "\(progress.available) / \(progress.total)")
                    items("未收錄", progress.missing)
                    items("可學但未接觸", progress.unseen)
                    items("高風險", progress.atRisk)
                } footer: {
                    Text("以 \(exam.timeZoneID) 考試當日零時為期限。高風險包含已到期或上次間隔檢查答錯的項目。")
                }
                Section {
                    evidence("英選中", progress.english, progress.total)
                    items("英選中未驗證（可學）", progress.english.unchecked)
                    evidence("中選英", progress.chinese, progress.total)
                    items("中選英未驗證（可學）", progress.chinese.unchecked)
                    LabeledContent("雙向皆已驗證", value: "\(progress.both) / \(progress.total)")
                } header: {
                    Text("目前進度 · 最近一次獨立間隔檢查")
                } footer: {
                    Text("答錯也算有驗證。翻卡與等待選項不算間隔檢查。未收錄項目保留在總數中。")
                }
                if exam.isActive(at: now) {
                    ForecastSection(session: session, exam: exam)
                        .id(ForecastKey(exams: session.exams, step: session.step, minutes: session.dailyMinutes,
                                        normal: session.normalMinutes, completed: session.todayCompleted))
                } else {
                    Text("考試已結束。保留考試範圍與學習紀錄，進度會隨平常複習更新。")
                }
                Button("刪除考試", role: .destructive) { removing = true }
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

    @ViewBuilder private func items(_ title: String, _ list: [ExamItem]) -> some View {
        if list.isEmpty {
            LabeledContent(title, value: "0")
        } else {
            NavigationLink {
                let entries = Dictionary(uniqueKeysWithValues: session.catalog.words.map { ($0.id, $0) })
                List(list, id: \.self) { item in
                    if let id = item.wordID, let word = entries[id] { WordLabel(entry: word) }
                    else { LabeledContent(item.term, value: "未收錄") }
                }.navigationTitle(title)
            } label: { LabeledContent(title, value: "\(list.count)") }
        }
    }

    private func evidence(_ title: String, _ direction: ExamProgress.Direction, _ total: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text("答對 \(direction.correct) / \(total) · 已驗證 \(direction.checked) / \(total)")
            if direction.checked > 0 {
                Text("已驗證正確率 \(Double(direction.correct) / Double(direction.checked), format: .percent.precision(.fractionLength(0)))")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ForecastKey: Hashable {
    let exams: [StudyExam]
    let step: Int
    let minutes: Int
    let normal: Int
    let completed: Int
}

private struct ForecastSection: View {
    let session: StudySession
    let exam: StudyExam
    @State private var scenarios: [ExamForecast.Scenario] = []
    @State private var running = true
    @State private var failed = false

    var body: some View {
        Section {
            if running {
                HStack {
                    ProgressView("預估中")
                    Spacer()
                    Button("取消") { running = false }
                }
                .task(id: exam) {
                    do {
                        let forecast = ExamForecast(session: session, exam: exam)
                        let result = try await forecast.run()
                        try Task.checkCancellation()
                        scenarios = result
                        running = false
                    } catch is CancellationError {
                        return
                    } catch {
                        failed = true
                        running = false
                    }
                }
            } else {
                if failed { Text("無法完成預估") }
                ForEach(scenarios, id: \.title) { scenario in
                    let p = scenario.progress
                    VStack(alignment: .leading, spacing: 5) {
                        Text("\(scenario.title) · 每日約 \(scenario.dailyTime)").font(.headline)
                        Text("已接觸 \(p.reached) / \(p.total) · 可學但未接觸 \(p.unseen.count)")
                        Text("雙向已驗證 \(p.both) / \(p.total)")
                        Text("英選中已驗證 \(p.english.checked) · 中選英已驗證 \(p.chinese.checked)")
                        Text("尚缺雙向驗證 \(p.total - p.both) 項，含未收錄 \(p.missing.count) 項")
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline).accessibilityElement(children: .combine)
                }
                Button("重新預估") { failed = false; running = true }
            }
        } header: {
            Text(scenarios.first?.truncated == true ? "近期粗估 · 僅模擬前 90 個學習日" : "考前預估")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if session.recentDailySeconds == nil { Text("近期紀錄不足，以假設時間比較。") }
                Text("所有考試共用時間。今天以 \(session.dailyMinutes) 分鐘按情境比例估算，再扣除已用時間。保守情境假設投入再減半，每題多花四分之一時間。")
                Text("依通用高中重要義項與用法安排。實際投入與作答會有波動，情境僅供參考，不代表考試分數。時間不足時會延後部分複習，可增加時間或調整期限。")
            }
        }
    }
}
