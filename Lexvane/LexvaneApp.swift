import SwiftUI

@main
struct LexvaneApp: App {
    var body: some Scene {
        WindowGroup {
            StudyRoot()
        }
    }
}

private struct StudyRoot: View {
    @State private var session: StudySession?
    @State private var failed = false

    var body: some View {
        #if DEBUG
        if StudyWord.previewWords.isEmpty {
            NoCatalog()
        } else if let session {
            TabView {
                Tab("字典", systemImage: "book") { DictionaryView(session: session) }
                Tab("學習", systemImage: "rectangle.stack") { PracticeView(session: session) }
            }
        } else if failed {
            ContentUnavailableView {
                Label("無法讀取學習紀錄", systemImage: "exclamationmark.triangle")
            } actions: {
                Button("再試一次", action: load)
            }
        } else {
            ProgressView().onAppear(perform: load)
        }
        #else
        NoCatalog()
        #endif
    }

    #if DEBUG
    private func load() {
        do {
            let folder = URL.applicationSupportDirectory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let catalog = Catalog(words: StudyWord.previewWords, version: "demo-2")
            session = try StudySession(catalog: catalog, url: folder.appending(path: "practice.sqlite"),
                                       policy: PracticePolicy.bundled())
        } catch {
            failed = true
        }
    }
    #endif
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
