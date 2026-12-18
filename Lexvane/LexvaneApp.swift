import SwiftUI

@main
struct LexvaneApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            StudyRoot(catalog: .preview)
            #else
            NoCatalog()
            #endif
        }
    }
}

private struct StudyRoot: View {
    let catalog: Catalog
    private enum Page: Hashable { case dictionary, study, exams }
    @State private var page = Page.dictionary
    @State private var practicePath: [PracticeMode] = []
    @State private var session: StudySession?
    @State private var store: StudyStore?
    @State private var settings = false
    @State private var loadError: String?
    @State private var failed = false

    var body: some View {
        content.sheet(isPresented: $settings) {
            if let store {
                DataSettings(store: store, session: session) { replacement in
                    practicePath = []
                    page = .dictionary
                    failed = false
                    loadError = nil
                    session = replacement
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if catalog.words.isEmpty {
            NoCatalog()
        } else if let session {
            TabView(selection: $page) {
                Tab("字典", systemImage: "book", value: Page.dictionary) {
                    DictionaryView(session: session) { settings = true }
                }
                Tab("學習", systemImage: "rectangle.stack", value: Page.study) {
                    PracticeView(session: session, path: $practicePath)
                }
                Tab("考試", systemImage: "calendar", value: Page.exams) {
                    ExamListView(session: session)
                }
            }
            .id(ObjectIdentifier(session))
            .onChange(of: page) {
                guard page == .study else { return }
                do { try session.prepareToday() } catch { failed = true }
            }
            .modifier(SaveFailure(showing: $failed))
        } else if let loadError {
            ContentUnavailableView {
                Label("無法讀取學習紀錄", systemImage: "exclamationmark.triangle")
            } description: {
                Text(loadError)
            } actions: {
                Button("再試一次", action: load)
                if store != nil {
                    Button("從備份還原或清除資料") { settings = true }
                }
            }
        } else {
            ProgressView().onAppear(perform: load)
        }
    }

    private func load() {
        loadError = nil
        do {
            let store = StudyStore(folder: .applicationSupportDirectory, catalog: catalog, policy: try .bundled())
            self.store = store
            let loaded = try store.open()
            let wasExtra = loaded.presentation?.extra == true
            if loaded.feedback?.correct == true, let shown = loaded.presentation {
                try loaded.next(shown.id)
            }
            try loaded.prepareNext()
            if !wasExtra, !loaded.enrolledWords.isEmpty, loaded.current != nil,
               loaded.presentation != nil || !loaded.todayFinished {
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
    var body: some View {
        ContentUnavailableView("尚未安裝詞庫", systemImage: "book.closed",
                               description: Text("此版本未附離線詞庫，暫時無法查字或練習。請使用含詞庫的版本。"))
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
