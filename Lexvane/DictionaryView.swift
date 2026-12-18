import SwiftUI

struct DictionaryView: View {
    let session: StudySession
    @State private var query = ""
    @State private var path: [StudyWord] = []
    @State private var importing = false
    @State private var failed = false

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = session.catalog.search(term)
        NavigationStack(path: $path) {
            List {
                if term.isEmpty && !session.recent.isEmpty {
                    Section("最近查詢") { rows(Array(session.recent.prefix(3))) }
                }
                Section(term.isEmpty ? "範例詞庫 · 未審核" : "搜尋結果") {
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
                }
            }
            .listStyle(.plain)
            .navigationTitle("字典")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜尋英文單字或詞形")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .toolbar {
                Button("批次加入", systemImage: "list.bullet.clipboard") { importing = true }
                    .labelStyle(.titleAndIcon)
            }
            .navigationDestination(for: StudyWord.self) { EntryView(session: session, entry: $0) }
            .sheet(isPresented: $importing) { BatchView(session: session) }
        }
        .onChange(of: path) { old, new in
            if new.count > old.count, let word = new.last {
                do { try session.open(word) } catch { failed = true }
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

    var body: some View {
        let added = session.enrolled.contains(entry.id)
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
            }
            Section("例句") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(entry.example).font(.title3).lineSpacing(3)
                    Text(entry.translation).foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }
            Section {
                Button {
                    do { try session.add([entry]) } catch { failed = true }
                } label: {
                    Label(added ? "已加入學習" : "加入學習", systemImage: added ? "checkmark" : "plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(added)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            } footer: {
                Text("範例詞庫 · 未審核")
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

private struct BatchView: View {
    let session: StudySession
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @FocusState private var editing: Bool
    @State private var failed = false

    var body: some View {
        let batch = session.catalog.preview(input, enrolled: session.enrolled)
        NavigationStack {
            Form {
                Section("貼上英文單字，每行一個") {
                    TextEditor(text: $input)
                        .focused($editing)
                        .frame(minHeight: 110)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                Section("待加入 \(batch.newWords.count) · 重複或已加入 \(batch.duplicates)") {
                    ForEach(batch.newWords) { WordLabel(entry: $0) }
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
                    .disabled(batch.newWords.isEmpty)
                }
            }
            .modifier(SaveFailure(showing: $failed))
        }
    }
}
