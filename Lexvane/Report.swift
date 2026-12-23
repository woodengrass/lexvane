import SwiftUI

extension EnvironmentValues {
    @Entry var reportTransport: @Sendable (URLRequest) async throws -> (Data, URLResponse) = ReportPost.transmit
}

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

    private var missingInput: String? {
        guard case .missing(let input) = self else { return nil }
        let term = input.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard term.utf8.count <= 60, term.split(separator: " ").count <= 4 else { return nil }
        return term
    }

    // Keep directly posted terms within the report service's accepted format.
    fileprivate var missingTerm: String? {
        guard let term = missingInput,
              term.wholeMatch(of: #/[A-Za-z]+(?:[-' .&][A-Za-z]+)*\.?/#) != nil else { return nil }
        return term
    }

    fileprivate var missingSpelling: String? {
        if let missingTerm { return missingTerm }
        guard let term = missingInput,
              term.wholeMatch(of: #/(?:[0-9]+-?[A-Za-z]+|[A-Za-z]+-[0-9]+)/#) != nil else { return nil }
        return term
    }

    fileprivate var directEndpoint: URL? {
        if case .missing = self, missingTerm == nil { return nil }
        return ReportPost.endpoint
    }

    var receiptDetails: (kind: MissingReports.Kind, label: String) {
        switch self {
        case .missing(let term): (.missing, term.trimmingCharacters(in: .whitespaces))
        case .entry(let word): (.entry, word.word)
        case .question(let exercise): (.question, exercise.entry.word)
        case .prompt(let exercise): (.prompt, exercise.entry.word)
        }
    }

    var cambridgeURL: URL? {
        guard let missingSpelling else { return nil }
        var components = URLComponents(string: "https://dictionary.cambridge.org/search/english-chinese-traditional/direct/")
        components?.queryItems = [URLQueryItem(name: "q", value: missingSpelling)]
        return components?.url
    }

    func text(version: String, issue: String, note: String) -> String? {
        guard note.count <= Self.noteLimit else { return nil }
        let item: String
        switch self {
        case .missing:
            guard let missingSpelling else { return nil }
            item = "缺詞：\(missingSpelling)"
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

    var failureMessage: String? {
        switch self {
        case .offline: "目前離線，請連線後再送出。"
        case .invalid: "回報過大或格式不符，未送出。"
        case .failed: "無法確認收件，請稍後再試。"
        case .received: nil
        }
    }
}

@MainActor func dismissReceivedReport(_ dismiss: DismissAction) {
    UINotificationFeedbackGenerator().notificationOccurred(.success)
    dismiss()
    AccessibilityNotification.Announcement("已收到回報").post()
}

struct ReportPost: Codable {
    #if DEBUG && targetEnvironment(simulator) && LEXVANE_LOCAL_REPORTS
    static let endpoint = URL(string: "http://127.0.0.1:8787/v1/reports")
    static let channel = "本機測試"
    #elseif DEBUG
    static let endpoint = URL(string: "https://reports.lexvane.app/beta/v1/reports")
    static let channel = "測試區"
    #elseif LEXVANE_PRODUCTION_REPORTS
    static let endpoint = URL(string: "https://reports.lexvane.app/v1/reports")
    static let channel = "正式區"
    #else
    static let endpoint: URL? = nil
    static let channel = ""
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
        switch await delivery(to: url, transport: transport) {
        case .result(let result): result
        case .rateLimited: .failed
        }
    }

    enum Delivery {
        case result(ReportResult)
        case rateLimited
    }

    func delivery(to url: URL, transport: (URLRequest) async throws -> (Data, URLResponse) = Self.transmit) async -> Delivery {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (data, response) = try await transport(request)
            guard let http = response as? HTTPURLResponse else { return .result(.failed) }
            if http.statusCode == 429 { return .rateLimited }
            return .result(result(status: http.statusCode, data: data))
        } catch {
            return .result(ReportResult(error: error))
        }
    }

    static func transmit(_ request: URLRequest) async throws -> (Data, URLResponse) {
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

@MainActor @Observable final class MissingReports {
    enum Status: Equatable { case unreported, failed, queued, sending, reported }

    enum Kind: String, Codable {
        case missing, entry, question, prompt, bug

        var title: String {
            switch self {
            case .missing: "缺詞"
            case .entry: "詞條"
            case .question: "題目"
            case .prompt: "題幹或單字卡"
            case .bug: "App 問題"
            }
        }
    }

    struct Receipt: Codable, Identifiable, Equatable {
        let kind: Kind
        let label: String
        let id: String
        let channel: String
        let date: Date?

        private enum CodingKeys: String, CodingKey { case kind, label = "term", id, channel, date }

        init(kind: Kind, label: String, id: String, channel: String, date: Date) {
            self.kind = kind
            self.label = label
            self.id = id
            self.channel = channel
            self.date = date
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            kind = try fields.decodeIfPresent(Kind.self, forKey: .kind) ?? .missing
            label = try fields.decode(String.self, forKey: .label)
            id = try fields.decode(String.self, forKey: .id)
            channel = try fields.decode(String.self, forKey: .channel)
            date = try fields.decodeIfPresent(Date.self, forKey: .date)
        }

        func isActive(at now: Date, legacyDate: Date?) -> Bool {
            let cutoff = now.addingTimeInterval(-90 * 24 * 60 * 60)
            return (date ?? legacyDate ?? .distantPast) > cutoff
        }
    }

    private struct Saved: Codable {
        var channel: String
        var receipts: [String: [Receipt]] = [:]
        var pending: [String: ReportPost] = [:]
        var queue: [String] = []
        var attempts: [Date] = []
        var waitUntil: Date?
        var legacyReceiptDate: Date?

        mutating func addReceipt(kind: Kind, label: String, id: String, date: Date) {
            let label = String(label.prefix(60))
            let key = label.lowercased()
            if receipts[key]?.contains(where: { $0.id == id }) != true {
                receipts[key, default: []].append(Receipt(kind: kind, label: label, id: id, channel: channel, date: date))
            }
        }

        func activeReceipts(_ now: Date) -> [String: [Receipt]] {
            return receipts.compactMapValues { receipts in
                let active = receipts.filter { $0.isActive(at: now, legacyDate: legacyReceiptDate) }
                return active.isEmpty ? nil : active
            }
        }

        mutating func finish(_ key: String, received: Bool) {
            queue.removeFirst()
            if received { pending[key] = nil }
        }
    }

    private let folder: URL
    private var file: URL { folder.appending(path: "receipts.json") }
    private var saved: Saved
    private let now: () -> Date
    private let wait: (TimeInterval) async throws -> Void
    private let deliver: (ReportPost) async -> ReportPost.Delivery
    private var current: String?
    private var storageFailed = false
    private var failedToQueue: Set<String> = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var eraseGeneration = UUID()

    init(folder: URL, channel: String = ReportPost.channel, now: @escaping () -> Date = Date.init,
         wait: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         deliver: @escaping (ReportPost) async -> ReportPost.Delivery = { post in
             guard let url = ReportPost.endpoint else { return .result(.failed) }
             return await post.delivery(to: url)
         }) {
        self.folder = folder.appending(path: "MissingReports", directoryHint: .isDirectory)
        self.now = now
        self.wait = wait
        self.deliver = deliver
        let file = self.folder.appending(path: "receipts.json")
        let previous = try? JSONDecoder().decode(Saved.self, from: Data(contentsOf: file))
        if let previous, previous.channel == channel {
            saved = previous
        } else {
            saved = Saved(channel: channel, receipts: previous?.receipts ?? [:], legacyReceiptDate: previous?.legacyReceiptDate)
        }
        // Old receipts have no timestamp. The original file's modification date bounds their age.
        if saved.legacyReceiptDate == nil, saved.receipts.values.joined().contains(where: { $0.date == nil }) {
            saved.legacyReceiptDate = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        pruneReceipts()
    }

    func receipts(for term: String? = nil) -> [Receipt] {
        let active = saved.activeReceipts(now())
        let receipts = if let term {
            (active[term.lowercased()] ?? []).filter { $0.kind == .missing }
        } else {
            active.values.flatMap { $0 }
        }
        return receipts.sorted {
            let left = $0.date ?? .distantPast
            let right = $1.date ?? .distantPast
            return left == right ? $0.id < $1.id : left > right
        }
    }

    func pruneReceipts() {
        let active = saved.activeReceipts(now())
        if active != saved.receipts { try? update { $0.receipts = active } }
    }

    func status(_ term: String) -> Status {
        let key = term.lowercased()
        if hasMissingReceipt(key) { return .reported }
        if current == key { return .sending }
        if saved.queue.contains(key), !storageFailed { return .queued }
        if saved.pending[key] != nil || failedToQueue.contains(key) { return .failed }
        return .unreported
    }

    private func hasMissingReceipt(_ key: String) -> Bool {
        let date = now()
        return saved.receipts[key]?.contains {
            $0.kind == .missing && $0.isActive(at: date, legacyDate: saved.legacyReceiptDate)
        } == true
    }

    func unreported(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        return terms.compactMap { input in
            guard let term = ReportTarget.missing(input).missingTerm, seen.insert(term.lowercased()).inserted else { return nil }
            let status = status(term)
            return status == .unreported || status == .failed ? term : nil
        }
    }

    func enqueue(_ terms: [String], version: String) {
        let terms = unreported(terms)
        guard !terms.isEmpty else { return }
        do {
            try update { next in
                for term in terms {
                    let key = term.lowercased()
                    guard !next.queue.contains(key),
                          let post = next.pending[key] ?? ReportPost(.missing(term), version: version, issue: "未收錄", note: "")
                    else { continue }
                    next.pending[key] = post
                    next.queue.append(key)
                }
            }
            failedToQueue.subtract(terms.map { $0.lowercased() })
            resume()
        } catch {
            failedToQueue.formUnion(terms.map { $0.lowercased() })
        }
    }

    func resume() {
        guard worker == nil, !saved.queue.isEmpty else { return }
        storageFailed = false
        worker = Task {
            await drain()
            if !Task.isCancelled { worker = nil }
        }
    }

    func waitForIdle() async { await worker?.value }

    func erase() throws {
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        worker?.cancel()
        worker = nil
        eraseGeneration = UUID()
        saved = Saved(channel: saved.channel)
        current = nil
        storageFailed = false
        failedToQueue.removeAll()
    }

    func send(_ post: ReportPost, to endpoint: URL, kind: Kind, label: String,
              transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)) async -> ReportResult {
        let generation = eraseGeneration
        let result = await post.send(to: endpoint, transport: transport)
        if result == .received, generation == eraseGeneration {
            let date = now()
            var next = saved
            next.receipts = next.activeReceipts(date)
            next.addReceipt(kind: kind, label: label, id: post.id, date: date)
            if kind == .missing { next.pending[label.lowercased()] = nil }
            // Keep the only copy of a confirmed ID even if writing to disk fails.
            saved = next
            try? persist(next)
        }
        return result
    }

    private func update(_ change: (inout Saved) -> Void) throws {
        var next = saved
        next.receipts = next.activeReceipts(now())
        change(&next)
        try persist(next)
        saved = next
    }

    private func persist(_ next: Saved) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var folder = folder
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try folder.setResourceValues(resources)
        try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func drain() async {
        // Persist the request and its place in the window before sending. A restart
        // retries the same payload and ID even if the server already accepted it.
        let window: TimeInterval = 61
        do {
            while !Task.isCancelled, let key = saved.queue.first {
                guard let post = saved.pending[key], !hasMissingReceipt(key) else {
                    try update { $0.finish(key, received: true) }
                    continue
                }
                let date = now()
                let attempts = saved.attempts.filter { date.timeIntervalSince($0) < window }
                let nextSlot = attempts.count >= 30 ? attempts[0].addingTimeInterval(window) : date
                let delay = max(nextSlot, saved.waitUntil ?? date).timeIntervalSince(date)
                if delay > 0 {
                    try await wait(delay)
                    continue
                }
                try update {
                    $0.attempts = attempts + [date]
                    $0.waitUntil = nil
                }
                current = key
                let result = await deliver(post)
                guard !Task.isCancelled else { return }
                current = nil
                try update { next in
                    switch result {
                    case .rateLimited:
                        next.waitUntil = now().addingTimeInterval(window)
                    case .result(.received):
                        next.addReceipt(kind: .missing, label: key, id: post.id, date: now())
                        next.finish(key, received: true)
                    case .result:
                        next.finish(key, received: false)
                    }
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            current = nil
            storageFailed = true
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
        if case .missing = target {
            if let term = target.missingSpelling {
                if target.directEndpoint != nil {
                    MissingReportButton(term: term, version: version, iconOnly: iconOnly)
                } else {
                    formButton
                }
            }
        } else {
            formButton
        }
    }

    private var formButton: some View {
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

private struct MissingReportButton: View {
    let term: String
    let version: String
    let iconOnly: Bool
    @Environment(MissingReports.self) private var reports
    @State private var showDetails = false
    @State private var showReceipt = false

    var body: some View {
        let status = reports.status(term)
        let label = switch status {
        case .unreported: "回報缺詞"
        case .failed: "無法確認，重試"
        case .queued: "等待送出"
        case .sending: "回報中"
        case .reported: "已回報"
        }
        let symbol = switch status {
        case .unreported: "flag"
        case .failed: "exclamationmark.circle"
        case .queued: "clock"
        case .sending: "flag"
        case .reported: "checkmark.circle.fill"
        }
        let icon = Group {
            if status == .sending { ProgressView() }
            else { Image(systemName: symbol) }
        }
        Button {
            if status == .reported { showReceipt = true }
            else { reports.enqueue([term], version: version) }
        } label: {
            Group {
                if iconOnly { icon }
                else { Label { Text(label) } icon: { icon } }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(status == .sending || status == .queued)
        .accessibilityLabel("\(label)：\(term)")
        .accessibilityValue(status == .unreported || status == .failed ? "未回報" : "")
        .accessibilityHint(accessibilityHint(status))
        .accessibilityAction(named: Text("補充說明")) { showDetails = true }
        .contextMenu {
            Button("補充說明", systemImage: "square.and.pencil") { showDetails = true }
        }
        .sheet(isPresented: $showDetails) {
            ReportView(target: .missing(term), version: version)
        }
        .sheet(isPresented: $showReceipt) {
            NavigationStack {
                ReportDeletionView(term: term)
                    .toolbar { Button("完成") { showReceipt = false } }
            }
        }
    }

    private func accessibilityHint(_ status: MissingReports.Status) -> String {
        switch status {
        case .unreported, .failed: "點一下立即送出。"
        case .reported: "查看回報編號。"
        default: ""
        }
    }
}

struct ReportAllMissingButton: View {
    let terms: [String]
    let version: String
    @Environment(MissingReports.self) private var reports

    var body: some View {
        if ReportPost.endpoint != nil, terms.compactMap({ ReportTarget.missing($0).missingTerm }).count > 1 {
            let available = reports.unreported(terms)
            if !available.isEmpty {
                Button {
                    reports.enqueue(available, version: version)
                } label: {
                    Label("回報全部（\(available.count)）", systemImage: "flag.2.crossed")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityHint("立即送出尚未回報的缺詞。")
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
    @Environment(\.reportTransport) private var transport
    @Environment(MissingReports.self) private var reports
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
            if let term = target.missingSpelling {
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
        guard sending == nil, let endpoint = target.directEndpoint else { return }
        noteFocused = false
        guard let post = ReportPost(target, version: version, issue: target.issues[issue], note: note, retry: lastPost) else {
            result = .invalid
            return
        }
        lastPost = post
        result = nil
        sending = Task {
            let details = target.receiptDetails
            let delivered = await reports.send(post, to: endpoint, kind: details.kind, label: details.label, transport: transport)
            guard !Task.isCancelled else { return }
            if delivered == .received {
                dismissReceivedReport(dismiss)
            } else {
                result = delivered
            }
            sending = nil
        }
    }

    @ViewBuilder private func delivery(text: String?) -> some View {
        if let message = result?.failureMessage {
            Text(message)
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

    private var submission: some View {
        let text = target.text(version: version, issue: target.issues[issue], note: note)
        return VStack(spacing: 10) {
            ReportPrivacyNotice(summary: privacySummary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if note.count > ReportTarget.noteLimit {
                Text("備註過長，請刪減 \(note.count - ReportTarget.noteLimit) 字。")
                    .foregroundStyle(.red)
            }
            if target.directEndpoint != nil {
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
        switch target.directEndpoint?.scheme {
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
                .disabled(sending != nil)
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
                    .disabled(sending != nil)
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
                    Button("取消") { dismiss() }
                        .disabled(sending != nil)
                }
            }
        }
        .interactiveDismissDisabled(sending != nil)
        .onDisappear { sending?.cancel() }
        .modifier(SaveFailure(showing: $saveFailed))
    }
}
