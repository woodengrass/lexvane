import AVFAudio
import SwiftUI
import UniformTypeIdentifiers

struct DictionaryView: View {
    let catalog: Catalog
    let session: StudySession
    @Binding var query: String
    @Binding var path: [String]
    let showSettings: () -> Void
    @State private var failed = false

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let recent = term.isEmpty ? catalog.dictionaryMatches(session.recent, limit: 20) : []
        NavigationStack(path: Binding(get: { path }, set: navigate)) {
            List {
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
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜尋英文單字或詞形")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("設定", systemImage: "gearshape", action: showSettings)
                }
            }
            .navigationDestination(for: String.self) { id in
                if let entry = catalog.dictionary[id], let word = entry.senses.first(where: { $0.id == id })?.study {
                    EntryView(session: session, version: catalog.version, entry: entry, initial: word)
                }
            }
        }
        .modifier(SaveFailure(showing: $failed))
    }

    private func navigate(_ destination: [String]) {
        if destination.count > path.count, let id = destination.last,
           let word = catalog.dictionary[id]?.senses.first(where: { $0.id == id })?.study {
            do { try session.open(word) } catch { failed = true }
        }
        path = destination
    }

    private func rows(_ words: [StudyWord]) -> some View {
        let key = Catalog.key(query)
        return ForEach(words) { word in
            let alias = key.isEmpty ? nil : word.aliases.first { Catalog.key($0) == key }
            NavigationLink(value: word.id) {
                HStack {
                    if let group = catalog.dictionary[word.id], group.senses.count > 1 {
                        VStack(alignment: .leading, spacing: 4) {
                            WordLabel(entry: word, alias: alias).heading
                            ForEach(group.parts) { part in
                                let meanings = part.senses.map(\.study.meaning).joined(separator: "、")
                                Text("\(part.label) · \(meanings)").font(.subheadline).foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            let count = group.senses.filter { session.enrolled.contains($0.id) }.count
                            if count > 0 {
                                Text("已加入 \(count)／\(group.senses.count) 個詞義").font(.footnote).foregroundStyle(.tint)
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        WordLabel(entry: word, alias: alias)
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
    let entry: DictionaryEntry
    let initial: StudyWord
    private let supportingText = Color.primary.opacity(0.76)
    @State private var expandedExamples = Set<String>()
    @State private var reporting: StudyWord?
    @State private var failed = false
    @State private var speech = AVSpeechSynthesizer()
    @State private var missingVoice = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                wordHeading
                ForEach(entry.parts) { part in
                    VStack(alignment: .leading, spacing: 16) {
                        Text(part.label)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(supportingText)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(part.senses.enumerated()), id: \.element.id) { index, sense in
                            senseRow(sense, number: index + 1)
                        }
                    }
                }
                #if DEBUG
                if version == Catalog.preview.version {
                    Text("範例詞庫 · 未審核").font(.footnote).foregroundStyle(supportingText)
                }
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if entry.senses.count > 1 {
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
        .alert("找不到本機英文語音，請在 iPhone 設定中安裝。", isPresented: $missingVoice) {
            Button("好") {}
        }
        .modifier(SaveFailure(showing: $failed))
    }

    private var wordHeading: some View {
        var seen = Set<String>()
        let forms = entry.senses.flatMap(\.study.aliases).filter { seen.insert(Catalog.key($0)).inserted }
        let title = Text(initial.word)
            .font(.largeTitle.bold())
            .accessibilityAddTraits(.isHeader)
        return VStack(alignment: .leading, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    title.fixedSize()
                    pronunciationButton
                }
                VStack(alignment: .leading, spacing: 0) {
                    title
                    pronunciationButton
                }
            }
            if !forms.isEmpty {
                Text(forms.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(supportingText)
            }
        }
    }

    private var pronunciationButton: some View {
        Button {
            let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en-") }
            guard let voice = voices.first(where: { $0.language == "en-US" }) ?? voices.first else {
                missingVoice = true
                return
            }
            let utterance = AVSpeechUtterance(string: initial.word)
            utterance.voice = voice
            speech.stopSpeaking(at: .immediate)
            speech.speak(utterance)
        } label: {
            actionIcon("speaker.wave.2")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("英文發音")
    }

    private func senseRow(_ sense: DictionarySense, number: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("\(number).")
                    Text(sense.study.meaning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.headline)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                if let session {
                    lookupSuggestion(session, word: sense.study)
                    enrollment(session, word: sense.study)
                }
            }
            usage(sense)
        }
    }

    private func usage(_ sense: DictionarySense) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if sense.study.partOfSpeech.contains("・") {
                ForEach(sense.study.partOfSpeech.components(separatedBy: "・"), id: \.self) { part in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(part).font(.caption.weight(.semibold)).foregroundStyle(supportingText)
                        ForEach(sense.examples.filter { $0.part == part }, id: \.english) { example($0) }
                        ForEach(sense.collocations.filter { $0.part == part }, id: \.english) { collocation($0) }
                    }
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) { Capsule().fill(.tertiary).frame(width: 2) }
                }
            } else {
                if let first = sense.examples.first {
                    examples(first, for: sense)
                }
                if !sense.collocations.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(sense.collocations, id: \.english) { collocation($0) }
                    }
                    .padding(.leading, 12)
                }
            }
        }
    }

    private func examples(_ first: DictionarySense.Pair, for sense: DictionarySense) -> some View {
        let expanded = expandedExamples.contains(sense.id)
        return VStack(alignment: .leading, spacing: 8) {
            if sense.examples.count > 1 {
                HStack(alignment: .top, spacing: 0) {
                    example(first)
                    Button {
                        if expanded { expandedExamples.remove(sense.id) }
                        else { expandedExamples.insert(sense.id) }
                    } label: {
                        actionIcon(expanded ? "chevron.up" : "chevron.down", font: .footnote.weight(.semibold))
                            .foregroundStyle(supportingText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "收合其他例句" : "展開其他例句")
                }
            } else {
                example(first)
            }
            if expanded {
                ForEach(sense.examples.dropFirst(), id: \.english) { example($0) }
            }
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(.tertiary)
                .frame(width: 2)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }

    private func collocation(_ pair: DictionarySense.Pair) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(pair.english).fontWeight(.medium)
                if let translation = pair.translation {
                    Text(translation).foregroundStyle(supportingText)
                }
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 2) {
                Text(pair.english).fontWeight(.medium)
                if let translation = pair.translation {
                    Text(translation).foregroundStyle(supportingText)
                }
            }
        }
        .font(.footnote)
    }

    @ViewBuilder private func enrollment(_ session: StudySession, word: StudyWord) -> some View {
        let added = session.isPersonallyAdded(word.id)
        if session.enrolled.contains(word.id) && !added {
            Menu {
                Button("加入個人紀錄", systemImage: "plus") { changeEnrollment(session, word: word) }
            } label: {
                actionIcon("checkmark")
            }
            .accessibilityLabel("已加入考試範圍")
            .accessibilityHint(word.meaning)
        } else {
            Button {
                changeEnrollment(session, word: word, removing: added)
            } label: {
                actionIcon(added ? "checkmark" : "plus.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(added ? "從加入紀錄移除" : "加入學習")
            .accessibilityHint(word.meaning)
        }
    }

    private func changeEnrollment(_ session: StudySession, word: StudyWord, removing: Bool = false) {
        do {
            if removing { try session.removeAdditions([word.id]) }
            else { try session.addFromDictionary(word) }
        } catch { failed = true }
    }

    @ViewBuilder private func lookupSuggestion(_ session: StudySession, word: StudyWord) -> some View {
        let day = session.plan.day(containing: session.now())
        if !session.enrolled.contains(word.id) && session.insights.shouldSuggest(word.id, on: day, entry: session.catalog.dictionary[word.id]) {
            Menu {
                Section("最近常查") {
                    Button("加入學習", systemImage: "plus.circle") { changeEnrollment(session, word: word) }
                    Button("先不用") {
                        do { try session.record(.insight(.dismissLookup(word.id, day))) }
                        catch { failed = true }
                    }
                }
            } label: {
                actionIcon("clock.arrow.circlepath", font: .subheadline)
            }
            .accessibilityLabel("最近常查這個字，要加入學習嗎？")
        }
    }

    private func actionIcon(_ name: String, font: Font = .body) -> some View {
        Image(systemName: name)
            .font(font)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }

    private func example(_ value: DictionarySense.Pair) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value.english).font(.body).lineSpacing(3)
            if let translation = value.translation {
                Text(translation).font(.subheadline).foregroundStyle(supportingText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct UnlistedTermRow: View {
    let term: String
    let reportVersion: String?

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(term).font(.headline)
                Text("未收錄").font(.subheadline).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if let reportVersion {
                ReportButton(target: .missing(term), version: reportVersion, title: "回報缺詞：\(term)", iconOnly: true)
            }
        }
    }
}

struct ImportSenseRow: View {
    let row: Catalog.ImportRow
    var existing: Set<String> = []
    var unavailable = false
    var missingReportVersion: String? = nil
    let select: (Set<String>) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if unavailable {
                UnlistedTermRow(term: row.term, reportVersion: missingReportVersion)
            } else {
                Text(row.term)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
                if row.selected.isEmpty {
                    Text("未選取").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            ForEach(row.core) { sense($0) }
            if !row.other.isEmpty {
                DisclosureGroup {
                    ForEach(row.other) { sense($0) }
                } label: {
                    let selected = row.other.filter { row.selected.contains($0.id) }.count
                    let added = row.other.filter { existing.contains($0.id) }.count
                    VStack(alignment: .leading, spacing: 2) {
                        Text("其他 \(row.other.count) 個")
                        if selected > 0 {
                            Label("已選 \(selected) 個", systemImage: "checkmark.circle.fill")
                                .font(.subheadline)
                        }
                        if added > 0 {
                            Label("已加入 \(added) 個", systemImage: "checkmark.seal")
                                .font(.subheadline)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44)
                }
            }
        }
    }

    @ViewBuilder private func sense(_ word: StudyWord) -> some View {
        let selected = row.selected.contains(word.id)
        let added = existing.contains(word.id)
        let isHeadword = Catalog.key(word.word) == Catalog.key(row.term)
        let part = isHeadword ? word.partOfSpeech : "\(word.word) · \(word.partOfSpeech)"
        let accessibilityState = added ? "已加入" : selected ? "已選取" : "未選取"
        let content = HStack(alignment: .top, spacing: 10) {
            Image(systemName: added ? "checkmark.seal" : selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(word.meaning).foregroundStyle(.primary)
                Text(added ? "\(part) · 已加入" : part)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: 44)
        .contentShape(Rectangle())

        if added {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(row.term) · \(part) · \(word.meaning)")
                .accessibilityValue(accessibilityState)
        } else {
            Button {
                var next = row.selected
                if selected { next.remove(word.id) } else { next.insert(word.id) }
                select(next)
            } label: { content }
                .buttonStyle(.plain)
                .accessibilityLabel("\(row.term) · \(part) · \(word.meaning)")
                .accessibilityValue(accessibilityState)
        }
    }
}

func importText(from result: Result<URL, any Error>) throws -> String {
    let url = try result.get()
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    let text = try String(contentsOf: url, encoding: .utf8)
    return String(text.dropFirst(text.first == "\u{feff}" ? 1 : 0))
}

struct BatchView: View {
    let session: StudySession
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .body) private var editorHeight = 110.0
    @State private var input = ""
    @State private var importing = false
    @State private var importFailed = false
    @State private var selections: [String: Set<String>] = [:]
    @FocusState private var editing: Bool
    @State private var failed = false

    var body: some View {
        let batch = session.catalog.preview(input, enrolled: session.additionIDs, selections: selections)
        NavigationStack {
            Form {
                Section("英文單字或片語 · 每行一項") {
                    TextEditor(text: $input)
                        .focused($editing)
                        .frame(minHeight: min(editorHeight, 160), maxHeight: 240)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityLabel("英文單字或片語，每行一項")
                    Button("匯入 UTF-8 文字檔", systemImage: "doc") {
                        editing = false
                        importing = true
                    }
                }
                if !batch.rows.isEmpty {
                    Section("待加入 \(batch.newWords.count)") {
                        ForEach(batch.rows) { row in
                            ImportSenseRow(row: row, existing: batch.existing) { selections[row.id] = $0 }
                        }
                    }
                }
                if !batch.repeated.isEmpty {
                    Section("重複 \(batch.repeated.count) · 不會重複加入") {
                        Text(batch.repeated.joined(separator: "、"))
                    }
                }
                if !batch.missing.isEmpty {
                    Section("未收錄 · 不會加入") {
                        ReportAllMissingButton(terms: batch.missing, version: session.catalog.version)
                        ForEach(batch.missing, id: \.self) { term in
                            UnlistedTermRow(term: term, reportVersion: session.catalog.version)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: input) {
                let keys = Set(Catalog.importTerms(input).map(session.catalog.importKey))
                selections = selections.filter { keys.contains($0.key) }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText]) { result in
                do {
                    let text = try importText(from: result)
                    input += (input.isEmpty ? "" : "\n") + text
                } catch { importFailed = true }
            }
            .alert("無法讀取檔案，請選擇 UTF-8 文字檔。", isPresented: $importFailed) { Button("好") {} }
            .navigationTitle("批次加入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起鍵盤", systemImage: "keyboard.chevron.compact.down") { editing = false }
                        .labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("加入 \(batch.newWords.count) 個") {
                        do {
                            try session.add(batch.newWords)
                            dismiss()
                        } catch { failed = true }
                    }
                    .disabled(batch.newWords.isEmpty)
                }
            }
            .modifier(SaveFailure(showing: $failed))
        }
    }

}
