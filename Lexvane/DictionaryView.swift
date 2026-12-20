import AVFAudio
import SwiftUI
import UniformTypeIdentifiers

struct DictionaryView: View {
    let catalog: Catalog
    let session: StudySession?
    @Binding var interacting: Bool
    @Binding var pendingLookups: [(StudyWord, Date)]
    @State private var searching = false
    let showSettings: () -> Void
    @State private var query = ""
    @State private var path: [StudyWord] = []
    @State private var importing = false
    @State private var failed = false

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let recent = term.isEmpty ? catalog.dictionaryMatches(session?.recent ?? [], limit: 20) : []
        NavigationStack(path: $path) {
            List {
                if let session, term.isEmpty, !session.undoableIDs.isEmpty {
                    Section {
                        Button("撤銷最近加入的 \(session.undoableIDs.count) 個單字", systemImage: "arrow.uturn.backward") {
                            do { try session.undoAddition() } catch { failed = true }
                        }
                    } footer: {
                        Text("保留考試用字與已出題的單字。")
                    }
                }
                if term.isEmpty {
                    if !recent.isEmpty {
                        Section("最近查詢") { rows(recent) }
                    }
                } else {
                    let matches = catalog.dictionaryMatches(catalog.search(term))
                    if matches.isEmpty {
                        let suggestions = catalog.suggestions(term)
                        if !suggestions.isEmpty {
                            Section("拼字建議") { rows(suggestions) }
                        }
                    }
                    Section("搜尋結果") {
                        if matches.isEmpty {
                            let target = ReportTarget.missing(query)
                            ContentUnavailableView {
                                Label("尚未收錄「\(term)」", systemImage: "magnifyingglass").lineLimit(2)
                            } description: {
                                Text("請確認拼字，或試試原形。")
                            } actions: {
                                VStack(spacing: 16) {
                                    ReportButton(target: target, version: catalog.version, title: "回報缺詞")
                                        .buttonStyle(.bordered)
                                    if let url = target.cambridgeURL {
                                        Link("到 Cambridge 查詢", destination: url)
                                            .buttonStyle(.borderless)
                                    }
                                }
                                .labelStyle(.titleAndIcon)
                            }
                        } else {
                            rows(matches)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .overlay {
                if term.isEmpty && recent.isEmpty {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 96, weight: .light))
                        .foregroundStyle(.secondary.opacity(0.24))
                        .accessibilityLabel("沒有最近查詢")
                        .allowsHitTesting(false)
                }
            }
            .navigationTitle("字典")
            .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜尋英文單字或詞形")
            .onChange(of: searching) { if searching { interacting = true } }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("設定", systemImage: "gearshape", action: showSettings)
                        .disabled(session == nil)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("批次加入", systemImage: "list.bullet.clipboard") { importing = true }
                        .labelStyle(.titleAndIcon)
                        .disabled(session == nil)
                }
            }
            .navigationDestination(for: StudyWord.self) { word in
                if let entry = catalog.dictionary[word.id] {
                    EntryView(session: session, entry: entry, initial: word, version: catalog.version, open: open)
                }
            }
            .sheet(isPresented: $importing) { if let session { BatchView(session: session) } }
        }
        .onChange(of: path) { old, new in
            if new.count > old.count, let word = new.last {
                interacting = true
                do { try open(word) } catch { failed = true }
            }
        }
        .modifier(SaveFailure(showing: $failed))
    }

    private func open(_ word: StudyWord) throws {
        if let session { try session.open(word, at: session.now()) }
        else { pendingLookups.append((word, Date())) }
    }

    private func rows(_ words: [StudyWord]) -> some View {
        let key = Catalog.key(query)
        return ForEach(words) { word in
            let alias = key.isEmpty ? nil : word.aliases.first { Catalog.key($0) == key }
            NavigationLink(value: word) {
                HStack {
                    if let group = catalog.dictionary[word.id], group.senses.count > 1 {
                        VStack(alignment: .leading, spacing: 4) {
                            WordLabel(entry: word, alias: alias).heading
                            ForEach(group.parts) { part in
                                let meanings = part.senses.map(\.study.meaning).joined(separator: "、")
                                Text("\(part.id) · \(meanings)").font(.subheadline).foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            let count = group.senses.filter { session?.enrolled.contains($0.id) == true }.count
                            if count > 0 {
                                Text("已加入 \(count)／\(group.senses.count) 個詞義").font(.footnote).foregroundStyle(.tint)
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        WordLabel(entry: word, alias: alias)
                        Spacer()
                        if session?.enrolled.contains(word.id) == true {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                                .accessibilityLabel("已加入")
                        }
                    }
                }
            }
        }
    }
}

struct WordLabel: View {
    let entry: StudyWord
    var alias: String? = nil

    @ViewBuilder var heading: some View {
        Text(entry.word).font(.headline)
        if let alias { Text("詞形：\(alias)").font(.footnote).foregroundStyle(.secondary) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            heading
            Text("\(entry.partOfSpeech) · \(entry.meaning)").font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

private struct EntryView: View {
    let session: StudySession?
    let version: String
    let open: (StudyWord) throws -> Void
    let entry: DictionaryEntry
    let initial: StudyWord
    @State private var expandedID: String?
    @State private var reporting: StudyWord?
    @State private var failed = false
    @State private var speech = AVSpeechSynthesizer()
    @State private var missingVoice = false

    init(session: StudySession?, entry: DictionaryEntry, initial: StudyWord, version: String, open: @escaping (StudyWord) throws -> Void) {
        self.version = version
        self.open = open
        self.session = session
        self.entry = entry
        self.initial = initial
        _expandedID = State(initialValue: initial.id)
    }

    var body: some View {
        let multiple = entry.senses.count > 1
        List {
            Section {
                if !multiple {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(initial.partOfSpeech).font(.subheadline).foregroundStyle(.secondary)
                        Text(initial.meaning).font(.title3.weight(.medium))
                        forms(initial)
                    }
                    .padding(.vertical, 6)
                }
                Button("英文發音", systemImage: "speaker.wave.2") {
                    let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en-") }
                    guard let voice = voices.first(where: { $0.language == "en-US" }) ?? voices.first else {
                        missingVoice = true
                        return
                    }
                    let utterance = AVSpeechUtterance(string: initial.word)
                    utterance.voice = voice
                    speech.stopSpeaking(at: .immediate)
                    speech.speak(utterance)
                }
                .alert("找不到本機英文語音，請在 iPhone 設定中安裝。", isPresented: $missingVoice) {
                    Button("好") {}
                }
            }
            if multiple {
                ForEach(entry.parts) { part in
                    Section(part.id) {
                        ForEach(part.senses) { sense in
                            senseRow(sense)
                        }
                    }
                }
            } else if let sense = entry.senses.first {
                usage(sense)
            }
            #if DEBUG
            if version == Catalog.preview.version {
                Section {} footer: { Text("範例詞庫 · 未審核") }
            }
            #endif
        }
        .navigationTitle(initial.word)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if multiple {
                    Menu("回報詞條錯誤", systemImage: "flag") {
                        ForEach(entry.senses) { sense in
                            Button("\(sense.study.partOfSpeech) · \(sense.study.meaning)") { reporting = sense.study }
                        }
                    }
                } else {
                    ReportButton(target: .entry(initial), version: version, title: "回報詞條錯誤")
                }
            }
        }
        .sheet(item: $reporting) { word in
            ReportView(target: .entry(word), version: version)
        }
        .modifier(SaveFailure(showing: $failed))
    }

    @ViewBuilder private func forms(_ word: StudyWord) -> some View {
        if !word.aliases.isEmpty {
            Text(word.aliases.joined(separator: " · ")).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func senseRow(_ sense: DictionarySense) -> some View {
        let expanded = expandedID == sense.id
        Button {
            expandedID = expanded ? nil : sense.id
            if !expanded {
                do { try open(sense.study) } catch { failed = true }
            }
        } label: {
            HStack {
                Text(sense.study.meaning).font(.headline)
                Spacer()
                if session?.enrolled.contains(sense.id) == true {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint).accessibilityLabel("已加入")
                }
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.subheadline).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "已展開" : "已收合")
        if expanded {
            forms(sense.study)
            usage(sense)
        }
    }

    @ViewBuilder private func usage(_ sense: DictionarySense) -> some View {
        let word = sense.study
        if let first = sense.examples.first {
            VStack(alignment: .leading, spacing: 10) {
                Text("例句").font(.subheadline).foregroundStyle(.secondary)
                pair(first)
                if sense.examples.count > 1 {
                    DisclosureGroup("其他例句（\(sense.examples.count - 1)）") {
                        ForEach(sense.examples.dropFirst(), id: \.english) { pair($0) }
                    }
                }
            }
            .padding(.vertical, 6)
        }
        if !sense.collocations.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("常用搭配").font(.subheadline).foregroundStyle(.secondary)
                ForEach(sense.collocations, id: \.english) { pair($0) }
            }
            .padding(.vertical, 6)
        }
        if let session { enrollment(session, word: word) }
    }

    @ViewBuilder private func enrollment(_ session: StudySession, word: StudyWord) -> some View {
        let added = session.enrolled.contains(word.id)
        let canUndo = session.undoableIDs == [word.id]
        let day = session.plan.day(containing: session.now())
        if !added && session.insights.shouldSuggest(word.id, on: day) {
            VStack(alignment: .leading, spacing: 8) {
                Text("最近常查這個字，要加入學習嗎？")
                Button("先不用") {
                    do { try session.record(.insight(.dismissLookup(word.id, day))) }
                    catch { failed = true }
                }
                .buttonStyle(.borderless)
            }
        }
        Button {
            do {
                if canUndo { try session.undoAddition() }
                else { try session.add([word]) }
            } catch { failed = true }
        } label: {
            if canUndo {
                Label("已加入學習 · 撤銷加入", systemImage: "arrow.uturn.backward")
                    .frame(maxWidth: .infinity)
            } else {
                Label(added ? "已加入學習" : "加入學習", systemImage: added ? "checkmark" : "plus")
                    .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(added && !canUndo)
        if added {
            WordMasteryView(session: session, entry: word).rows
        }
    }

    private func pair(_ value: DictionarySense.Pair) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value.english).font(.body).lineSpacing(3)
            if let translation = value.translation {
                Text(translation).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct WordMasteryView: View {
    let session: StudySession
    let entry: StudyWord

    var body: some View {
        Section("掌握狀態") { rows }
    }

    @ViewBuilder var rows: some View {
        let date = session.now()
        LabeledContent("英選中", value: label(.englishToChinese, at: date))
        LabeledContent("中選英", value: label(.chineseToEnglish, at: date))
    }

    private func label(_ direction: Exercise.Direction, at date: Date) -> String {
        let status = session.memory.status(self.entry.id, direction: direction, at: date)
        if status.lastReview == nil && session.paused.contains(where: {
            $0.entryID == entry.id && $0.direction == direction
        }) { return "已暫停" }
        return status.label
    }
}

struct UnderuseSection: View {
    let session: StudySession
    @State private var failed = false

    var body: some View {
        let date = session.now()
        let day = session.plan.day(containing: date)
        let usage = session.recentUsage
        if usage.remind, !session.todayFinished {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("近兩週的練習時間比預計少，可隨時調整平常時間。")
                    if session.exams.contains(where: { exam in
                        guard exam.isActive(at: date) else { return false }
                        let progress = exam.progress(memory: session.memory, at: date)
                        return progress.both < progress.total || !progress.atRisk.isEmpty
                    }) {
                        Text("照近期進度，考前可能練不完。可到「考試」查看預估。")
                            .foregroundStyle(.secondary)
                    }
                    Button("四週後再提醒") { save(.deferred(day)) }
                        .buttonStyle(.borderless)
                }
                .font(.subheadline)
                .onAppear {
                    if session.insights.reminded != day { save(.reminded(day)) }
                }
            }
            .modifier(SaveFailure(showing: $failed))
        }
    }

    private func save(_ event: InsightEvent) {
        do { try session.record(.insight(event)) } catch { failed = true }
    }
}

private struct BatchView: View {
    let session: StudySession
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var importing = false
    @State private var importFailed = false
    @State private var selections: [String: String] = [:]
    @State private var batch = Catalog.Batch()
    @FocusState private var editing: Bool
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Form {
                Section("貼上英文單字，每行一個") {
                    TextEditor(text: $input)
                        .focused($editing)
                        .frame(minHeight: 110)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("匯入 UTF-8 文字檔", systemImage: "doc") {
                        editing = false
                        importing = true
                    }
                }
                if !batch.ambiguous.isEmpty {
                    Section("多個詞條 · 請逐項確認") {
                        ForEach(batch.ambiguous, id: \.key) { item in
                            Picker(item.term, selection: $selections[item.key]) {
                                Text("請選擇").tag(String?.none)
                                ForEach(item.choices) { word in
                                    Text("\(word.word) · \(word.partOfSpeech) · \(word.meaning)").tag(Optional(word.id))
                                }
                            }
                            .pickerStyle(.navigationLink)
                        }
                    }
                }
                Section("待加入 \(batch.newWords.count)") {
                    ForEach(batch.newWords) { WordLabel(entry: $0) }
                }
                if !batch.existing.isEmpty {
                    Section("已加入 \(batch.existing.count)") {
                        ForEach(batch.existing) { WordLabel(entry: $0) }
                    }
                }
                if !batch.repeated.isEmpty {
                    Section("重複 \(batch.repeated.count) · 不會重複加入") {
                        Text(batch.repeated.joined(separator: "、"))
                    }
                }
                if !batch.missing.isEmpty {
                    Section("未收錄 · 不會加入") {
                        ForEach(batch.missing, id: \.self) { term in
                            ReportButton(target: .missing(term), version: session.catalog.version, title: "回報缺詞：\(term)")
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: input) {
                selections.removeAll()
                refreshPreview()
            }
            .onChange(of: selections) { refreshPreview() }
            .onChange(of: session.enrolled) { refreshPreview() }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText]) { result in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let text = try String(contentsOf: url, encoding: .utf8)
                    input += (input.isEmpty ? "" : "\n") + text.dropFirst(text.first == "\u{feff}" ? 1 : 0)
                } catch { importFailed = true }
            }
            .alert("無法讀取檔案，請選擇 UTF-8 文字檔。", isPresented: $importFailed) { Button("好") {} }
            .navigationTitle("批次加入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成輸入") { editing = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("加入 \(batch.newWords.count) 個") {
                        do {
                            try session.add(batch.newWords)
                            dismiss()
                        } catch { failed = true }
                    }
                    .disabled(batch.newWords.isEmpty || batch.unresolved)
                }
            }
            .modifier(SaveFailure(showing: $failed))
        }
    }

    private func refreshPreview() {
        batch = session.catalog.preview(input, enrolled: session.enrolled, selections: selections)
    }
}
