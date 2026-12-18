import AVFAudio
import SwiftUI
import UniformTypeIdentifiers

struct DictionaryView: View {
    let session: StudySession
    let showSettings: () -> Void
    @State private var query = ""
    @State private var path: [StudyWord] = []
    @State private var importing = false
    @State private var failed = false

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = session.catalog.search(term)
        NavigationStack(path: $path) {
            List {
                if term.isEmpty, !session.undoableIDs.isEmpty {
                    Section {
                        Button("撤銷最近加入的 \(session.undoableIDs.count) 個單字", systemImage: "arrow.uturn.backward") {
                            do { try session.undoAddition() } catch { failed = true }
                        }
                    } footer: {
                        Text("保留考試用字與已出題的單字。")
                    }
                }
                if term.isEmpty && !session.recent.isEmpty {
                    Section("最近查詢") { rows(Array(session.recent.prefix(3))) }
                }
                if matches.isEmpty {
                    let suggestions = session.catalog.suggestions(term)
                    if !suggestions.isEmpty {
                        Section("拼字建議") { rows(suggestions) }
                    }
                }
                Section {
                    if matches.isEmpty {
                        let target = ReportTarget.missing(query)
                        ContentUnavailableView {
                            Label("尚未收錄「\(term)」", systemImage: "magnifyingglass").lineLimit(2)
                        } description: {
                            Text("請確認拼字，或試試原形。")
                        } actions: {
                            VStack(spacing: 16) {
                                ReportButton(target: target, version: session.catalog.version, title: "回報缺詞")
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
                } header: {
                    if term.isEmpty {
                        #if DEBUG
                        Text("範例詞庫 · 未審核")
                        #else
                        Text("離線詞庫")
                        #endif
                    } else {
                        Text("搜尋結果")
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("字典")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜尋英文單字或詞形")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("設定", systemImage: "gearshape", action: showSettings)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("批次加入", systemImage: "list.bullet.clipboard") { importing = true }
                        .labelStyle(.titleAndIcon)
                }
            }
            .navigationDestination(for: StudyWord.self) { EntryView(session: session, entry: $0) }
            .sheet(isPresented: $importing) { BatchView(session: session) }
        }
        .onChange(of: path) { old, new in
            if new.count > old.count, let word = new.last {
                do { try session.open(word, at: session.now()) } catch { failed = true }
            }
        }
        .modifier(SaveFailure(showing: $failed))
    }

    private func rows(_ words: [StudyWord]) -> some View {
        ForEach(words) { word in
            NavigationLink(value: word) {
                HStack {
                    WordLabel(entry: word)
                    Spacer()
                    if session.enrolled.contains(word.id) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                            .accessibilityLabel("已加入")
                    }
                }
            }
        }
    }
}

struct WordLabel: View {
    let entry: StudyWord
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.word).font(.headline)
            Text("\(entry.partOfSpeech) · \(entry.meaning)").font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

private struct EntryView: View {
    let session: StudySession
    let entry: StudyWord
    @State private var failed = false
    @State private var speech = AVSpeechSynthesizer()
    @State private var missingVoice = false

    var body: some View {
        let added = session.enrolled.contains(entry.id)
        let canUndo = session.undoableIDs == [entry.id]
        let day = session.plan.day(containing: session.now())
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text(entry.partOfSpeech).font(.subheadline).foregroundStyle(.secondary)
                    Text(entry.meaning).font(.title3.weight(.medium))
                    if !entry.aliases.isEmpty {
                        Text(entry.aliases.joined(separator: " · ")).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
                Button("英文發音", systemImage: "speaker.wave.2") {
                    let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en-") }
                    guard let voice = voices.first(where: { $0.language == "en-US" }) ?? voices.first else {
                        missingVoice = true
                        return
                    }
                    let utterance = AVSpeechUtterance(string: entry.word)
                    utterance.voice = voice
                    speech.stopSpeaking(at: .immediate)
                    speech.speak(utterance)
                }
                .alert("找不到本機英文語音，請在 iPhone 設定中安裝。", isPresented: $missingVoice) {
                    Button("好") {}
                }
            }
            if added {
                WordMasteryView(session: session, entry: entry)
            }
            if !entry.example.isEmpty {
                Section("例句") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(entry.example).font(.title3).lineSpacing(3)
                        Text(entry.translation).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }
            }
            Section {
                if !added && session.insights.shouldSuggest(entry.id, on: day) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("最近常查這個字，要加入學習嗎？")
                        Button("先不用") {
                            do { try session.record(.insight(.dismissLookup(entry.id, day))) }
                            catch { failed = true }
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Button {
                    do {
                        if canUndo { try session.undoAddition() }
                        else { try session.add([entry]) }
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
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            } footer: {
                #if DEBUG
                Text("範例詞庫 · 未審核")
                #endif
            }
        }
        .navigationTitle(entry.word)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ReportButton(target: .entry(entry), version: session.catalog.version, title: "回報詞條錯誤")
            }
        }
        .modifier(SaveFailure(showing: $failed))
    }
}

struct WordMasteryView: View {
    let session: StudySession
    let entry: StudyWord

    var body: some View {
        let date = session.now()
        Section("掌握狀態") {
            LabeledContent("英選中", value: label(.englishToChinese, at: date))
            LabeledContent("中選英", value: label(.chineseToEnglish, at: date))
        }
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
    @FocusState private var editing: Bool
    @State private var failed = false

    var body: some View {
        let batch = session.catalog.preview(input, enrolled: session.enrolled, selections: selections)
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
            .onChange(of: input) { selections.removeAll() }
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
}
