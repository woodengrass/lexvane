import SwiftUI
import UniformTypeIdentifiers

struct ExamListView: View {
    let session: StudySession
    @Environment(\.locale) private var locale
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
                            Text(exam.dateLabel(locale: locale))
                                .font(.subheadline).foregroundStyle(.secondary)
                            ProgressView(value: progress.checkedFraction)
                                .accessibilityLabel("雙向已測")
                                .accessibilityValue(progress.checkedCount)
                            if progress.available == 0 {
                                Text("無可學詞").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
    }
}

private extension StudyExam {
    func dateLabel(locale: Locale) -> String {
        deadline.formatted(Date.FormatStyle(date: .numeric, time: .omitted, locale: locale, timeZone: timeZone))
    }

    func daysRemaining(at now: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: deadline).day ?? 0
    }
}

private extension ExamProgress {
    var checkedFraction: Double { available == 0 ? 0 : Double(both) / Double(available) }
    var checkedCount: String { available == 0 ? "無可學詞" : "\(both)/\(available)" }
}

private struct ExamProgressRing: View {
    let progress: ExamProgress

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().strokeBorder(.tint.opacity(0.16), lineWidth: 12)
                if progress.both > 0 {
                    Circle().inset(by: 6)
                        .trim(from: 0, to: progress.checkedFraction)
                        .stroke(.tint, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: 148, height: 148)
            .overlay {
                Text(progress.available == 0 ? "—" : progress.checkedCount)
                    .font(.title.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.45)
                    .padding(.horizontal, 18)
            }
            Text(progress.available == 0 ? "無可學詞" : "雙向已測")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("雙向已測")
        .accessibilityValue(progress.checkedCount)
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
    @Environment(\.locale) private var locale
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
                        ExamProgressRing(progress: progress)
                        Text(exam.dateLabel(locale: locale))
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
                        itemLink("待補強", progress.atRisk, icon: "exclamationmark.circle")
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
                itemLink("未接觸", progress.unseen)
                if !active { itemLink("待補強", progress.atRisk) }
            }
            direction("英選中", progress.english, total: progress.available)
            direction("中選英", progress.chinese, total: progress.available)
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
                    Label("\(title) \(list.count)", systemImage: icon)
                } else {
                    LabeledContent(title, value: "\(list.count)")
                }
            }
        }
    }

    private func direction(_ title: String, _ direction: ExamProgress.Direction, total: Int) -> some View {
        Section(title) {
            LabeledContent("已測", value: "\(direction.checked) / \(total)")
            if direction.checked > 0 {
                LabeledContent("最近答對", value: "\(direction.correct) / \(direction.checked)")
                LabeledContent("正確率", value: (Double(direction.correct) / Double(direction.checked))
                    .formatted(.percent.precision(.fractionLength(0))))
            }
            itemLink("\(title)未測", direction.unchecked)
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
    @State private var scenarios: [ExamForecast.Scenario] = []
    @State private var running = true
    @State private var failed = false

    var body: some View {
        Group {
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
            } else if let usual = scenarios.first {
                DisclosureGroup {
                    ForEach(scenarios, id: \.title) { scenario in scenarioRow(scenario) }
                    Button("重新預估") { running = true }
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("考前預估").font(.headline)
                            Text(summary(usual)).font(.subheadline).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "chart.line.uptrend.xyaxis")
                    }
                }
            } else {
                if failed { Text("無法完成預估") }
                Button("重新預估") { failed = false; running = true }
            }
        }
    }

    private func summary(_ scenario: ExamForecast.Scenario) -> String {
        let remaining = scenario.progress.available - scenario.progress.both
        if remaining == 0 { return "按設定可測完可學詞" }
        if scenario.truncated { return "前 90 個學習日後，還差 \(remaining) 項" }
        return "按設定還差 \(remaining) 項"
    }

    private func scenarioRow(_ scenario: ExamForecast.Scenario) -> some View {
        let p = scenario.progress
        return VStack(alignment: .leading, spacing: 5) {
            Text(scenario.title).font(.headline)
            Text("每日約 \(scenario.dailyTime)").foregroundStyle(.secondary)
            if scenario.truncated { Text("前 90 個學習日").foregroundStyle(.secondary) }
            Text("雙向已測 \(p.checkedCount)")
            Text("英選中 \(p.english.checked) · 中選英 \(p.chinese.checked)")
            Text("已接觸 \(p.reached) · 未接觸 \(p.unseen.count)")
            if !p.missing.isEmpty { Text("未收錄 \(p.missing.count) 項").foregroundStyle(.secondary) }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}
