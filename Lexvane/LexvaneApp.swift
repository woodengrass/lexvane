import SwiftUI

@main
struct LexvaneApp: App {
    private let vocabulary = Result<BundledVocabulary?, Error> {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return nil }
        #endif
        return try BundledVocabulary.load()
    }

    var body: some Scene {
        WindowGroup {
            switch vocabulary {
            case .success(let pack?):
                StudyRoot(catalog: pack.catalog, sources: pack.sources, wordlist: pack.wordlist)
            case .success(nil):
                #if DEBUG
                StudyRoot(catalog: .preview, sources: [], wordlist: nil)
                #else
                NoCatalog(damaged: false)
                #endif
            case .failure:
                NoCatalog(damaged: true)
            }
        }
    }
}

private struct StudyRoot: View {
    let catalog: Catalog
    let sources: [VocabularyPack.Source]
    let wordlist: VocabularyPack.Wordlist?
    private enum Page: Hashable { case dictionary, study, exams }
    @State private var page = Page.dictionary
    @State private var practicePath: [PracticeMode] = []
    @State private var session: StudySession?
    @State private var store: StudyStore?
    @State private var settings = false
    @State private var loadError: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var failed = false
    @State private var sessionID = UUID()
    @State private var interacting = false
    @State private var pendingLookups: [(StudyWord, Date)] = []

    var body: some View {
        content.sheet(isPresented: $settings) {
            if let store {
                DataSettings(store: store, session: session, version: catalog.version, sources: sources, wordlist: wordlist) { replacement in
                    practicePath = []
                    page = .dictionary
                    failed = false
                    loadError = nil
                    pendingLookups.removeAll()
                    sessionID = UUID()
                    session = replacement
                }
            }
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
        } else {
            TabView(selection: $page) {
                Tab("字典", systemImage: "book", value: Page.dictionary) {
                    DictionaryView(catalog: catalog, session: session, interacting: $interacting,
                                   pendingLookups: $pendingLookups) { settings = true }
                }
                Tab("學習", systemImage: "rectangle.stack", value: Page.study) {
                    if let session { PracticeView(session: session, path: $practicePath) }
                    else {
                        NavigationStack {
                            ProgressView()
                                .navigationTitle("學習")
                                .toolbar { ToolbarItem(placement: .topBarTrailing) { BatchAddButton(session: nil) } }
                        }
                    }
                }
                Tab("考試", systemImage: "calendar", value: Page.exams) {
                    if let session { ExamListView(session: session) }
                    else { ProgressView() }
                }
            }
            .id(sessionID)
            .task { if session == nil { await load() } }
            .onChange(of: scenePhase) {
                if scenePhase == .active { session?.refreshTimeZone() }
            }
            .onChange(of: page) {
                interacting = true
                guard page == .study, let session else { return }
                do { try session.prepareToday() } catch { failed = true }
            }
            .modifier(SaveFailure(showing: $failed))
        }
    }

    @concurrent
    nonisolated private static func restore(_ store: StudyStore) async throws -> sending (StudySession, Bool) {
        let loaded = try store.open(history: .recent)
        let wasExtra = loaded.presentation?.extra == true
        if loaded.feedback?.correct == true, let shown = loaded.presentation {
            try loaded.next(shown.id)
        }
        try loaded.prepareNext()
        let resume = !wasExtra && !loaded.enrolledWords.isEmpty && loaded.current != nil &&
            (loaded.presentation != nil || !loaded.todayFinished)
        return (loaded, resume)
    }

    private func load() async {
        do {
            let store = StudyStore(folder: .applicationSupportDirectory, catalog: catalog, policy: try .bundled())
            self.store = store
            let (loaded, resume) = try await Self.restore(store)
            while let (word, date) = pendingLookups.first {
                try loaded.open(word, at: date)
                pendingLookups.removeFirst()
            }
            if resume && !interacting {
                page = .study
                practicePath = [.today]
            }
            session = loaded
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
