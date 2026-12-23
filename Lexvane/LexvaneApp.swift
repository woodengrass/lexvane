import SwiftUI

@main
struct LexvaneApp: App {
    private let vocabulary = Result<BundledVocabulary?, Error> {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return nil }
        #endif
        return try BundledVocabulary.load()
    }
    #if DEBUG && targetEnvironment(simulator)
    private let qaStudyID = ProcessInfo.processInfo.environment["LEXVANE_QA_STUDY_ID"].flatMap(UUID.init(uuidString:))
    #endif

    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if let qaStudyID, let defaults = UserDefaults(suiteName: qaStudyID.uuidString) {
                StudyRoot(catalog: .preview, sources: [], wordlist: nil,
                          storeFolder: .temporaryDirectory.appending(path: qaStudyID.uuidString))
                    .defaultAppStorage(defaults)
                    .environment(\.reportTransport, Self.qaReportTransport)
            } else {
                bundledStudyRoot
            }
            #else
            bundledStudyRoot
            #endif
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private static func qaReportTransport(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let status = ProcessInfo.processInfo.environment["LEXVANE_QA_REPORT_STATUS"].flatMap(Int.init) ?? 503
        struct Post: Decodable { let id: String }
        let post = try JSONDecoder().decode(Post.self, from: request.httpBody ?? Data())
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { throw URLError(.badServerResponse) }
        return (Data("{\"id\":\"\(post.id)\"}".utf8), response)
    }
    #endif

    @ViewBuilder private var bundledStudyRoot: some View {
        switch vocabulary {
        case .success(let pack?):
            StudyRoot(catalog: pack.catalog, sources: pack.sources, wordlist: pack.wordlist)
        case .success(nil):
            #if DEBUG
            StudyRoot(catalog: .preview, sources: [], wordlist: nil)
            #else
            NoCatalogReports(damaged: false)
            #endif
        case .failure:
            NoCatalogReports(damaged: true)
        }
    }
}

private struct StudyRoot: View {
    let catalog: Catalog
    let sources: [VocabularyPack.Source]
    let wordlist: VocabularyPack.Wordlist?
    let storeFolder: URL
    @State private var missingReports: MissingReports

    init(catalog: Catalog, sources: [VocabularyPack.Source], wordlist: VocabularyPack.Wordlist?,
         storeFolder: URL = .applicationSupportDirectory) {
        self.catalog = catalog
        self.sources = sources
        self.wordlist = wordlist
        self.storeFolder = storeFolder
        _missingReports = State(initialValue: MissingReports(folder: storeFolder))
    }
    private enum Page: String { case dictionary, study, exams }
    private struct Routes: Codable {
        var dictionary: [String]
        var query: String
        var exams: [ExamRoute]
        var practice: [PracticeMode]
        var additions: Bool
    }
    private static let returnToStudyInterval: TimeInterval = 10 * 60
    @AppStorage("study.inactiveSince") private var inactiveSince: Double = 0
    @AppStorage("study.lastPage") private var lastPage: Page?
    @AppStorage("study.lastPageWasQuiz") private var lastPageWasQuiz = false
    @AppStorage("study.routes") private var savedRoutes = Data()
    @State private var page = Page.dictionary
    @State private var dictionaryPath: [String] = []
    @State private var dictionaryQuery = ""
    @State private var examPath: [ExamRoute] = []
    @State private var practicePath: [PracticeMode] = []
    @State private var showingAdditions = false
    @State private var session: StudySession?
    @State private var store: StudyStore?
    @State private var settings = false
    @State private var loadError: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var failed = false
    @State private var navigationID = UUID()
    @State private var restoredNavigation = false
    #if DEBUG && targetEnvironment(simulator)
    @State private var qaClockTimes = ProcessInfo.processInfo.environment["LEXVANE_QA_CLOCK_TIMES"]?
        .split(separator: ",").compactMap { TimeInterval($0) } ?? []
    #endif

    var body: some View {
        content.sheet(isPresented: $settings) {
            if let store {
                DataSettings(store: store, session: session, version: catalog.version, sources: sources, wordlist: wordlist) { replacement in
                    clearRoutes()
                    page = .dictionary
                    failed = false
                    loadError = nil
                    navigationID = UUID()
                    session = replacement
                    restoredNavigation = true
                    rememberLocation()
                }
            }
        }
        .task { if ReportPost.endpoint != nil { missingReports.resume() } }
        .modifier(ShakeBugReporting(screen: bugReportScreen, presentingOtherSheet: settings))
        .environment(missingReports)
        .onChange(of: scenePhase) { old, new in
            if new == .active { missingReports.pruneReceipts() }
            if old == .active {
                recordDeparture()
            } else if new == .active, inactiveSince != 0, let session {
                resume(session)
            }
        }
        .onChange(of: page) { rememberLocation() }
        .onChange(of: practicePath) { rememberLocation() }
        .onChange(of: dictionaryPath) { rememberLocation() }
        .onChange(of: dictionaryQuery) { rememberLocation() }
        .onChange(of: examPath) { rememberLocation() }
        .onChange(of: showingAdditions) { rememberLocation() }
    }

    private var bugReportScreen: BugReportScreen {
        if !restoredNavigation || loadError != nil { return .unavailable }
        switch page {
        case .dictionary: return .dictionary
        case .exams: return .exams
        case .study:
            guard let mode = practicePath.last, let session, session.presentation != nil else { return .study }
            return .studyQuestion(mode.questionNumber(in: session))
        }
    }

    @ViewBuilder private var content: some View {
        if catalog.words.isEmpty {
            NoCatalog(damaged: true)
        } else if let loadError {
            ContentUnavailableView {
                Label("無法讀取學習紀錄", systemImage: "exclamationmark.triangle")
            } description: {
                Text(loadError)
            } actions: {
                Button("再試一次") { self.loadError = nil }
                if store != nil {
                    Button("從備份還原或清除資料") { settings = true }
                }
            }
        } else if let session, restoredNavigation {
            TabView(selection: $page) {
                Tab("字典", systemImage: "book", value: Page.dictionary) {
                    DictionaryView(catalog: catalog, session: session, query: $dictionaryQuery,
                                   path: $dictionaryPath) { settings = true }
                }
                Tab("學習", systemImage: "rectangle.stack", value: Page.study) {
                    PracticeView(session: session, path: $practicePath, showingAdditions: $showingAdditions)
                }
                Tab("考試", systemImage: "calendar", value: Page.exams) {
                    ExamListView(session: session, path: $examPath)
                }
            }
            .id(navigationID)
            .onChange(of: page) {
                guard page == .study else { return }
                do { try session.prepareToday() } catch { failed = true }
            }
            .modifier(SaveFailure(showing: $failed))
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task { if session == nil { await load() } }
        }
    }

    private func absenceTimestamp() -> TimeInterval {
        #if DEBUG && targetEnvironment(simulator)
        if !qaClockTimes.isEmpty { return qaClockTimes.removeFirst() }
        #endif
        return Date.now.timeIntervalSinceReferenceDate
    }

    private func recordDeparture() {
        var timestamp = absenceTimestamp()
        #if DEBUG && targetEnvironment(simulator)
        if let simulated = ProcessInfo.processInfo.environment["LEXVANE_QA_AWAY_SECONDS"],
           let seconds = TimeInterval(simulated) {
            timestamp -= seconds
        }
        #endif
        inactiveSince = timestamp
        rememberLocation()
    }

    private func rememberLocation() {
        guard restoredNavigation else { return }
        lastPage = page
        lastPageWasQuiz = page == .study && !practicePath.isEmpty
        let routes = Routes(dictionary: dictionaryPath, query: dictionaryQuery, exams: examPath,
                            practice: practicePath, additions: showingAdditions)
        if let data = try? JSONEncoder().encode(routes) { savedRoutes = data }
    }

    private func clearRoutes() {
        dictionaryPath = []
        dictionaryQuery = ""
        examPath = []
        practicePath = []
        showingAdditions = false
    }

    private func resume(_ session: StudySession) {
        let timestamp = absenceTimestamp()
        let coldLaunch = !restoredNavigation
        let longAbsence = inactiveSince != 0 &&
            timestamp - inactiveSince >= Self.returnToStudyInterval
        inactiveSince = 0
        session.refreshTimeZone()
        defer {
            restoredNavigation = true
            rememberLocation()
        }
        if longAbsence {
            if !coldLaunch {
                do { try session.prepareNext() } catch {
                    failed = true
                    return
                }
            }
            settings = false
            clearRoutes()
            // A long absence starts fresh navigation, including any presented sheets.
            navigationID = UUID()
            if session.todayFinished {
                page = .dictionary
            } else {
                page = .study
                practicePath = session.current == nil ? [] : [restoredMode(in: session)]
            }
        } else if coldLaunch {
            if let lastPage {
                page = lastPage
                if let routes = try? JSONDecoder().decode(Routes.self, from: savedRoutes) {
                    dictionaryPath = Array(routes.dictionary.map(catalog.currentID).prefix { catalog.dictionary[$0] != nil })
                    dictionaryQuery = routes.query
                    let examIDs = Set(session.exams.map(\.id))
                    examPath = Array(routes.exams.prefix { examIDs.contains($0.examID) })
                    if lastPage == .study {
                        practicePath = routes.practice
                        showingAdditions = routes.additions
                    }
                } else if lastPage == .study && lastPageWasQuiz {
                    practicePath = [restoredMode(in: session)]
                }
            }
        }
        if coldLaunch, session.current != nil {
            page = .study
            practicePath = [restoredMode(in: session)]
            showingAdditions = false
        }
    }

    private func restoredMode(in session: StudySession) -> PracticeMode {
        guard let shown = session.presentation, shown.extra == true else { return .today }
        let day = shown.day.map(session.plan.localStart) ?? session.plan.day(containing: shown.date)
        return .extra(day)
    }

    @concurrent
    nonisolated private static func restore(_ store: StudyStore) async throws -> sending StudySession {
        let loaded = try store.open(history: .recent)
        try loaded.prepareNext()
        return loaded
    }

    private func load() async {
        do {
            let store = StudyStore(folder: storeFolder, catalog: catalog, policy: try .bundled())
            self.store = store
            let loaded = try await Self.restore(store)
            session = loaded
            resume(loaded)
        } catch SQLiteFile.Failure.unsupportedSchema {
            loadError = "這個版本無法讀取裝置上的資料。請先更新 App，再試一次。"
        } catch {
            loadError = "請確認裝置已解鎖且有足夠空間，再試一次。"
        }
    }
}

private struct NoCatalog: View {
    let damaged: Bool

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label(damaged ? "無法讀取離線詞庫" : "此版本未附離線詞庫", systemImage: "book.closed")
            } description: {
                Text("暫時無法查字、學習或規劃考試。原有資料已保留，請更新至含完整詞庫的版本，切勿刪除 App。")
            } actions: {
                NavigationLink("隱私與資料") { PrivacyView() }
            }
        }
    }
}

private struct NoCatalogReports: View {
    let damaged: Bool
    @State private var reports = MissingReports(folder: .applicationSupportDirectory)

    var body: some View {
        NoCatalog(damaged: damaged)
            .modifier(ShakeBugReporting(screen: .unavailable))
            .environment(reports)
    }
}

struct SaveFailure: ViewModifier {
    @Binding var showing: Bool

    func body(content: Content) -> some View {
        content.alert("未能儲存紀錄", isPresented: $showing) {
            Button("好", role: .cancel) {}
        } message: {
            Text("請確認裝置有足夠的儲存空間，再試一次。")
        }
    }
}
