import SwiftUI

enum ReportTarget {
    case missing(String)
    case entry(StudyWord)
    case question(Exercise)
    case prompt(Exercise)

    var issues: [String] {
        switch self {
        case .missing: ["未收錄", "找不到詞形", "其他"]
        case .entry: ["詞義或詞性", "例句或翻譯", "拼字或詞形", "其他"]
        case .question: ["題意不清", "選項或正解", "其他"]
        case .prompt(let exercise):
            exercise.mode == .card ? ReportTarget.entry(exercise.entry).issues : ReportTarget.question(exercise).issues
        }
    }

    static let noteLimit = 300

    fileprivate var missingTerm: String? {
        guard case .missing(let input) = self else { return nil }
        let term = input.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard term.utf8.count <= 60,
              term.wholeMatch(of: #/[A-Za-z]+(?:[-' ][A-Za-z]+)*/#) != nil,
              term.split(separator: " ").count <= 4 else { return nil }
        return term
    }

    var cambridgeURL: URL? {
        guard let missingTerm else { return nil }
        var components = URLComponents(string: "https://dictionary.cambridge.org/search/english-chinese-traditional/direct/")
        components?.queryItems = [URLQueryItem(name: "q", value: missingTerm)]
        return components?.url
    }

    func text(version: String, issue: String, note: String) -> String? {
        guard note.count <= Self.noteLimit else { return nil }
        let item: String
        switch self {
        case .missing:
            guard let missingTerm else { return nil }
            item = "缺詞：\(missingTerm)"
        case .entry(let word): item = "詞條：\(word.word)（\(word.id)）"
        case .prompt(let exercise):
            item = "題目：\(exercise.prompt)（\(exercise.reportDescription)）"
        case .question(let exercise):
            let options = exercise.options.map(\.id).joined(separator: ",")
            item = "題目：\(exercise.entry.id)｜\(exercise.mode.rawValue)｜\(exercise.direction.rawValue)\n選項：\(options)"
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return "lexvane｜\(issue)\n\(item)\n詞庫版本：\(version)" + (trimmed.isEmpty ? "" : "\n備註：\(trimmed)")
    }
}

enum ReportResult {
    case received, offline, failed, invalid

    init(error: Error) {
        self = (error as? URLError)?.code == .notConnectedToInternet ? .offline : .failed
    }
}

struct ReportPost {
    #if DEBUG && targetEnvironment(simulator) && LEXVANE_LOCAL_REPORTS
    static let endpoint = URL(string: "http://127.0.0.1:8787/v1/reports")
    static let receipt = "本機測試已收到回報"
    #elseif DEBUG
    static let endpoint = URL(string: "https://reports.lexvane.app/beta/v1/reports")
    static let receipt = "Lexvane 測試區已收到回報"
    #elseif LEXVANE_PRODUCTION_REPORTS
    static let endpoint = URL(string: "https://reports.lexvane.app/v1/reports")
    static let receipt = "已收到回報"
    #else
    static let endpoint: URL? = nil
    static let receipt = ""
    #endif

    let id: String
    let body: Data

    init?(_ target: ReportTarget, version: String, issue: String, note: String, retry: ReportPost? = nil) {
        guard target.issues.contains(issue), note.count <= ReportTarget.noteLimit else { return nil }
        var fields: [String: Any] = ["version": version, "issue": issue]
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { fields["note"] = trimmed }
        switch target {
        case .missing:
            guard let term = target.missingTerm else { return nil }
            fields["kind"] = "missing"
            fields["term"] = term
        case .entry(let word):
            fields["kind"] = "entry"
            fields["entryID"] = word.id
        case .question(let exercise):
            let ids = exercise.options.map(\.id)
            guard exercise.mode != .card, (2...8).contains(ids.count),
                  Set(ids).count == ids.count, ids.contains(exercise.entry.id) else { return nil }
            fields["kind"] = "question"
            fields["entryID"] = exercise.entry.id
            fields["optionIDs"] = ids
            fields["mode"] = exercise.mode.rawValue
            fields["direction"] = exercise.direction.rawValue
        case .prompt(let exercise):
            guard !exercise.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  exercise.prompt.count <= 512 else { return nil }
            fields["kind"] = "prompt"
            fields["prompt"] = exercise.prompt
            fields["mode"] = exercise.mode.rawValue
            fields["direction"] = exercise.direction.rawValue
        }
        self.init(fields: fields, limit: 8192, retry: retry)
    }

    init?(fields: [String: Any], limit: Int, retry: ReportPost?) {
        var fields = fields
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if let retry {
            fields["id"] = retry.id
            if (try? JSONSerialization.data(withJSONObject: fields, options: options)) == retry.body {
                self = retry
                return
            }
        }
        id = UUID().uuidString.lowercased()
        fields["id"] = id
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: options),
               data.count <= limit else { return nil }
        body = data
    }

    func result(status: Int, data: Data) -> ReportResult {
        struct Receipt: Decodable { let id: String }
        guard status == 200 || status == 201,
              (try? JSONDecoder().decode(Receipt.self, from: data))?.id == id else { return .failed }
        return .received
    }

    func send(transport: (URLRequest) async throws -> (Data, URLResponse) = Self.transmit) async -> ReportResult {
        guard let url = Self.endpoint else { return .failed }
        return await send(to: url, transport: transport)
    }

    func send(to url: URL, transport: (URLRequest) async throws -> (Data, URLResponse) = Self.transmit) async -> ReportResult {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (data, response) = try await transport(request)
            guard let http = response as? HTTPURLResponse else { return .failed }
            return result(status: http.statusCode, data: data)
        } catch {
            return ReportResult(error: error)
        }
    }

    private static func transmit(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForResource = 20
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        return try await session.data(for: request, delegate: NoRedirect())
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

private extension Exercise {
    var reportDescription: String {
        let type = switch mode {
        case .card: "單字卡"
        case .choice: "選擇題"
        case .delayed: "延遲顯示選項的選擇題"
        }
        let translation = direction == .englishToChinese ? "英翻中" : "中翻英"
        return "\(type)・\(translation)"
    }
}

struct ReportFlag: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "flag")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(title))
    }
}

struct ReportButton: View {
    let target: ReportTarget
    let version: String
    var title = "回報錯誤"
    var iconOnly = false
    @State private var showing = false

    var body: some View {
        if case .missing = target, target.missingTerm == nil {
            EmptyView()
        } else {
            Group {
                if case .entry = target {
                    ReportFlag(title: title) { showing = true }
                } else if iconOnly {
                    ReportFlag(title: title) { showing = true }
                        .buttonStyle(.borderless)
                } else {
                    Button(title, systemImage: "flag") { showing = true }
                }
            }
            .sheet(isPresented: $showing) {
                ReportView(target: target, version: version)
            }
        }
    }
}

struct ReportView: View {
    let target: ReportTarget
    let version: String
    var localAnswer: (session: StudySession, id: UUID)?
    static let pauseExplanation = "這次作答不計分。"
    @State private var confirmingPause = false
    @State private var saveFailed = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var issue = 0
    @State private var note = ""
    @State private var lastPost: ReportPost?
    @State private var sending: Task<Void, Never>?
    @State private var result: ReportResult?
    @FocusState private var noteFocused: Bool

    private var paused: Bool {
        guard let localAnswer else { return false }
        return localAnswer.session.excludedAnswers.contains(localAnswer.id)
    }

    private func summary(_ title: String, type: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.title2.bold())
            Text("\(type) · 詞庫版本 \(version)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var reportItem: some View {
        switch target {
        case .missing:
            if let term = target.missingTerm {
                summary(term, type: "缺詞")
            }
        case .entry(let word):
            summary(word.word, type: "\(word.partOfSpeech) · \(word.meaning)")
            DisclosureGroup("附上的詞條編號") {
                Text(word.id).font(.footnote)
            }
        case .prompt(let exercise):
            summary(exercise.prompt, type: exercise.reportDescription)
        case .question(let exercise):
            summary(exercise.prompt, type: exercise.reportDescription)
            DisclosureGroup("附上的題目與選項編號") {
                Text("題目：\(exercise.entry.id)")
                Text("選項：\(exercise.options.map(\.id).joined(separator: "、"))")
            }
            .font(.subheadline)
        }
    }

    private func send() {
        guard sending == nil, result != .received else { return }
        noteFocused = false
        guard let post = ReportPost(target, version: version, issue: target.issues[issue], note: note, retry: lastPost) else {
            result = .invalid
            return
        }
        lastPost = post
        result = nil
        sending = Task {
            result = await post.send()
            sending = nil
        }
    }

    @ViewBuilder private func delivery(text: String?) -> some View {
        if result == .received, let lastPost {
            Text(ReportPost.receipt)
                .font(.headline)
            Text("回報編號：\(lastPost.id)").textSelection(.enabled)
        } else {
            if let result {
                switch result {
                case .offline: Text("目前離線，請連線後再送出。")
                case .invalid: Text("回報過大或格式不符，未送出。")
                case .failed: Text("無法確認收件，請稍後再試。")
                case .received: EmptyView()
                }
                if let text {
                    Button("複製回報文字") {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button(action: send) {
                Text(sending != nil ? "送出中…" : result == nil ? "送出" : "確認重新送出")
                    .font(.headline).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(sending != nil || text == nil)
        }
    }

    private var submission: some View {
        let text = target.text(version: version, issue: target.issues[issue], note: note)
        return VStack(spacing: 10) {
            if result != .received {
                ReportPrivacyNotice(summary: privacySummary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if note.count > ReportTarget.noteLimit {
                Text("備註過長，請刪減 \(note.count - ReportTarget.noteLimit) 字。")
                    .foregroundStyle(.red)
            }
            if ReportPost.endpoint != nil {
                delivery(text: text)
            } else {
                ShareLink(item: text ?? "") {
                    Text("送出").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .simultaneousGesture(TapGesture().onEnded { noteFocused = false })
                .disabled(text == nil)
            }
        }
        .font(.footnote)
        .multilineTextAlignment(.center)
    }

    private var privacySummary: String {
        let context = switch target {
        case .missing: "缺詞"
        case .entry: "詞條"
        case .question, .prompt: "題目"
        }
        let data = "\(context)、錯誤類型、詞庫版本及備註"
        switch ReportPost.endpoint?.scheme {
        case "https": return "按「送出」才將\(data)送給 Lexvane 開發者，保存 90 天。"
        case "http": return "按「送出」才將\(data)送到本機測試服務。"
        default: return "按「送出」才開啟分享；由你決定是否分享\(data)。"
        }
    }

    var body: some View {
        let inline = typeSize.isAccessibilitySize || verticalSize == .compact
        NavigationStack {
            Form {
                Section {
                    reportItem
                }
                Section {
                    Picker("錯誤類型", selection: $issue) {
                        ForEach(target.issues.indices, id: \.self) { Text(target.issues[$0]) }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        LabeledContent("備註（選填）") {
                            Text("\(note.count) / \(ReportTarget.noteLimit) 字")
                                .font(.footnote.monospacedDigit())
                        }
                        TextField("備註（選填）", text: $note, prompt: Text("請描述哪裡有誤"), axis: .vertical)
                            .focused($noteFocused)
                            .lineLimit(2...8)
                    }
                    .padding(.vertical, 6)
                }
                .disabled(sending != nil || result == .received)
                if let localAnswer {
                    Section {
                        if paused {
                            Label("已在本機暫停，已排除這次評分", systemImage: "checkmark.circle")
                        } else {
                            Button("在本機暫停這組題目並排除這次評分") {
                                noteFocused = false
                                confirmingPause = true
                            }
                            .alert("暫停這組題目？", isPresented: $confirmingPause) {
                                Button("確認暫停", role: .destructive) {
                                    do { try localAnswer.session.pause(localAnswer.id) }
                                    catch { saveFailed = true }
                                }
                                Button("取消", role: .cancel) {}
                            } message: {
                                Text(Self.pauseExplanation)
                            }
                        }
                    }
                }
                if inline {
                    Section {
                        submission
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !inline {
                    submission
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(Color(uiColor: .systemGroupedBackground))
                }
            }
            .navigationTitle("回報錯誤")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result == .received || paused ? "完成" : "取消") { dismiss() }
                }
            }
        }
        .onDisappear { sending?.cancel() }
        .modifier(SaveFailure(showing: $saveFailed))
    }
}
